import AviaryKit
import AviaryStorage
import Foundation
import GRDB

/// The SSH key a person chose for the runs: where its file is and its public half.
public struct SSHKeyChoice: Sendable, Equatable {
    public var path: String
    /// The key blob as an SSH agent lists it.
    public var publicKey: [UInt8]
    public var hasPassphrase: Bool

    public init(path: String, publicKey: [UInt8], hasPassphrase: Bool) {
        self.path = path
        self.publicKey = publicKey
        self.hasPassphrase = hasPassphrase
    }
}

/// The chosen key in the database and its passphrase in the Keychain. The key itself stays in
/// its file.
public struct SSHKeyStore: Sendable {
    /// The Keychain item of the passphrase. No credential may have this name.
    public static let slot = SlotName(reserved: "aviary-ssh-passphrase")
    /// The longest passphrase accepted, in bytes.
    public static let maximumPassphraseBytes = 1024

    private let database: AviaryDatabase
    private let secrets: any SecretStore

    public init(database: AviaryDatabase, secrets: any SecretStore) {
        self.database = database
        self.secrets = secrets
    }

    public func choice() async throws -> SSHKeyChoice? {
        try await database.read { db in
            try Row.fetchOne(db, sql: "SELECT path, publicKey, hasPassphrase FROM ssh_key").map {
                SSHKeyChoice(
                    path: $0["path"], publicKey: Array($0["publicKey"] as Data),
                    hasPassphrase: $0["hasPassphrase"])
            }
        }
    }

    /// The passphrase as typed, or nil when none is kept. The caller wipes it.
    public func passphrase() throws -> Data? {
        // Kept as base64: a secret is printable ASCII, a passphrase need not be.
        guard let secret = try secrets.read(slot: Self.slot) else { return nil }
        return secret.withBytes { Data(base64Encoded: Data($0)) }
    }

    public func choose(
        path: String, publicKey: [UInt8], passphrase: Data, now: EpochMicroseconds
    ) async throws {
        try await database.write { db in
            if passphrase.isEmpty {
                _ = try secrets.delete(slot: Self.slot)
            } else {
                try secrets.write(
                    slot: Self.slot, secret: Secret(bytes: passphrase.base64EncodedData()))
            }
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO ssh_key (id, path, publicKey, hasPassphrase, createdAt)
                    VALUES (1, ?, ?, ?, ?)
                    """,
                arguments: [path, Data(publicKey), !passphrase.isEmpty, now])
        }
    }

    public func remove() async throws {
        try await database.write { db in
            _ = try secrets.delete(slot: Self.slot)
            try db.execute(sql: "DELETE FROM ssh_key")
        }
    }
}
