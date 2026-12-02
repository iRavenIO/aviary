import AviaryKit
import AviaryStorage
import Foundation
import GRDB

/// Credential slots (spec 7.7, 12.7, ruling G14): the record in `credentials` and the secret in
/// a `SecretStore`. The two stay consistent: when one write fails, the other is undone.
///
/// Every change runs inside one database write transaction, which GRDB serialises, so two
/// changes never interleave. The secret store is changed first; when the database part fails,
/// the secret store is put back inside the same transaction. See `change(slot:action:_:)`.
public struct CredentialStore: Sendable {
    /// The longest label accepted. Spec is silent: starting value (ruling G17).
    public static let maximumLabelLength = 128
    /// The most hosts a slot names. Spec is silent: starting value (ruling G17).
    public static let maximumHosts = 32
    /// The longest host name (RFC 1035).
    public static let maximumHostLength = 253

    private let database: AviaryDatabase
    private let secrets: any SecretStore
    private let now: @Sendable () -> EpochMicroseconds

    public init(
        database: AviaryDatabase, secrets: any SecretStore,
        now: @escaping @Sendable () -> EpochMicroseconds = {
            EpochMicroseconds(Date().timeIntervalSince1970 * 1_000_000)
        }
    ) {
        self.database = database
        self.secrets = secrets
        self.now = now
    }

    // MARK: set

    /// Creates or replaces a slot. A replacement keeps `createdAt` and `lastUsedAt`.
    public func set(
        slot: SlotName, label: String, kind: CredentialKind, hosts: [String], secret: Secret
    ) async throws {
        try Self.validate(label: label)
        try kind.validate()
        try Self.validate(hosts: hosts)
        let hostsText = try Self.encode(hosts: hosts)
        let columns = kind.columns
        let createdAt = now()
        try await change(slot: slot, action: "set") { db in
            try secrets.write(slot: slot, secret: secret)
            try db.execute(
                sql: """
                    INSERT INTO credentials (id, label, header, format, hosts, createdAt)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET label = excluded.label,
                        header = excluded.header, format = excluded.format,
                        hosts = excluded.hosts
                    """,
                arguments: [
                    slot.rawValue, label, columns.header, columns.format, hostsText, createdAt,
                ])
        }
    }

    // MARK: remove

    /// Removes the record and the secret. Throws `.notFound` when neither exists.
    public func remove(slot: SlotName) async throws {
        try await change(slot: slot, action: "remove") { db in
            let hadItem = try secrets.delete(slot: slot)
            try db.execute(
                sql: "DELETE FROM credentials WHERE id = ?", arguments: [slot.rawValue])
            if db.changesCount == 0 && !hadItem {
                throw AviaryError(
                    .notFound, message: "The credential slot \(slot) does not exist.")
            }
        }
    }

    /// Runs one change of `slot` (ruling G19, A-4). Inside the write transaction it reads the
    /// secret store, runs `body`, and when `body` throws puts the secret store back before
    /// the transaction ends, so no other change can run between the failure and the undo.
    /// The commit itself can still fail after `body` returns; that undo runs outside the
    /// transaction, and `ChangeGate` keeps every other change of this process out until it
    /// is done.
    private func change(
        slot: SlotName, action: String, _ body: @escaping @Sendable (GRDB.Database) throws -> Void
    ) async throws {
        let undo = Undo()
        let secrets = self.secrets
        let database = self.database
        try await ChangeGate.shared.run {
            do {
                try await database.write { db in
                    let previous = try secrets.read(slot: slot)
                    undo.arm(slot: slot, previous: previous)
                    do {
                        try body(db)
                    } catch {
                        throw undo.restore(into: secrets, after: error, action: action)
                    }
                }
            } catch {
                // Armed only when the commit failed: an error inside `body` was undone above.
                throw undo.restore(into: secrets, after: error, action: action)
            }
        }
    }

    // MARK: list

    /// Every slot, by name. Reads only the database, never a secret.
    public func list() async throws -> [CredentialSlot] {
        try await database.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM credentials ORDER BY id").map(Self.slot)
        }
    }

    // MARK: read for a run

    /// The slot and its secret, for handing to `av-injector` at run start. Sets `lastUsedAt`.
    /// Throws `.credentialMissing` when the record or the secret is absent.
    public func readForRun(slot: SlotName) async throws -> (slot: CredentialSlot, secret: Secret) {
        let usedAt = now()
        return try await database.write { db in
            guard
                let row = try Row.fetchOne(
                    db, sql: "SELECT * FROM credentials WHERE id = ?", arguments: [slot.rawValue])
            else { throw Self.missing(slot) }
            guard let secret = try secrets.read(slot: slot) else { throw Self.missing(slot) }
            try db.execute(
                sql: "UPDATE credentials SET lastUsedAt = ? WHERE id = ?",
                arguments: [usedAt, slot.rawValue])
            var found = try Self.slot(row)
            found = CredentialSlot(
                name: found.name, label: found.label, kind: found.kind, hosts: found.hosts,
                createdAt: found.createdAt, lastUsedAt: usedAt)
            return (found, secret)
        }
    }

    // MARK: Helpers

    private static func missing(_ slot: SlotName) -> AviaryError {
        AviaryError(.credentialMissing, message: "The credential slot \(slot) holds no credential.")
    }

    private static func slot(_ row: Row) throws -> CredentialSlot {
        let id: String = row["id"]
        let hostsText: String = row["hosts"]
        guard let hosts = try? JSONDecoder().decode([String].self, from: Data(hostsText.utf8))
        else {
            throw AviaryError(
                .internal, message: "The hosts of credential slot \(id) are not a JSON list.")
        }
        return CredentialSlot(
            name: try SlotName(id), label: row["label"],
            kind: CredentialKind.fromColumns(header: row["header"], format: row["format"]),
            hosts: hosts, createdAt: row["createdAt"], lastUsedAt: row["lastUsedAt"])
    }

    static func validate(label: String) throws {
        guard !label.isEmpty, label.count <= maximumLabelLength,
            !label.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else {
            throw AviaryError(
                .invalidState,
                message:
                    "A credential label has 1 to \(maximumLabelLength) characters and no "
                    + "control characters.")
        }
    }

    /// Spec is silent: the host form. The host rules of the gateway policy (`CanonicalHost` in
    /// `gateway/internal/policy/host.go`, ruling G19, A-8), so a slot never names a host the
    /// policy refuses: lower case; labels of 1 to 63 letters, digits and inner hyphens; no
    /// empty label and no trailing dot; a last label that is neither all digits nor `0x` and
    /// hexadecimal; not `localhost` or a name under it. No wildcard and no address.
    static func validate(hosts: [String]) throws {
        guard hosts.count <= maximumHosts else {
            throw AviaryError(
                .invalidState, message: "A credential slot names at most \(maximumHosts) hosts.")
        }
        for host in hosts where !isValid(host: host) {
            throw AviaryError(
                .invalidState,
                message:
                    "A credential host is a lowercase host name of at most \(maximumHostLength) "
                    + "characters: labels of letters, digits and inner hyphens, a last label "
                    + "that is not a number, and not localhost.")
        }
    }

    static func isValid(host: String) -> Bool {
        let bytes = Array(host.utf8)
        guard !bytes.isEmpty, bytes.count <= maximumHostLength else { return false }
        let labels = bytes.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        for label in labels {
            guard let first = label.first, let last = label.last, label.count <= 63,
                first != UInt8(ascii: "-"), last != UInt8(ascii: "-"),
                label.allSatisfy({ isLowerAlnum($0) || $0 == UInt8(ascii: "-") })
            else { return false }
        }
        guard let lastLabel = labels.last, !looksNumeric(Array(lastLabel)) else { return false }
        return host != "localhost" && !host.hasSuffix(".localhost")
    }

    private static func isLowerAlnum(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
            || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
    }

    /// A label a resolver may read as a number: all digits, or `0x` and hexadecimal digits.
    private static func looksNumeric(_ label: [UInt8]) -> Bool {
        if label.starts(with: Array("0x".utf8)) {
            return label.dropFirst(2).allSatisfy {
                ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9"))
                    || ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "f"))
            }
        }
        return label.allSatisfy { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
    }

    private static func encode(hosts: [String]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(hosts), as: UTF8.self)
    }
}

/// What the secret store held before a change, so a failed change can put it back.
private final class Undo: @unchecked Sendable {
    private let lock = NSLock()
    private var slot: SlotName?
    private var previous: Secret?

    func arm(slot: SlotName, previous: Secret?) {
        lock.withLock {
            self.slot = slot
            self.previous = previous
        }
    }

    /// Puts the secret store back and returns the error to throw. Nothing to undo when the
    /// failure came before the store was read, or when an earlier call already put it back.
    func restore(into secrets: any SecretStore, after error: any Error, action: String)
        -> any Error
    {
        // Take and disarm, so a second call does nothing.
        let (slot, previous) = lock.withLock {
            defer {
                self.slot = nil
                self.previous = nil
            }
            return (self.slot, self.previous)
        }
        // Only AviaryError leaves the store. Another error's text is not passed on.
        let thrown: any Error =
            error as? AviaryError
            ?? AviaryError(
                .internal, message: "The credential \(action) failed in the database.")
        guard let slot else { return thrown }
        do {
            if let previous {
                try secrets.write(slot: slot, secret: previous)
            } else {
                try secrets.delete(slot: slot)
            }
        } catch {
            return AviaryError(
                .internal,
                message:
                    "The credential \(action) for slot \(slot) failed and the Keychain could "
                    + "not be put back; set or remove the slot again.")
        }
        return thrown
    }
}

/// Serialises the changes (`set`, `remove`) of every `CredentialStore` in this process, so an
/// undo that runs after a failed commit never overwrites a newer change. Waiters are served in
/// order.
private actor ChangeGate {
    static let shared = ChangeGate()

    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run(_ body: @Sendable () async throws -> Void) async throws {
        await acquire()
        do {
            try await body()
        } catch {
            release()
            throw error
        }
        release()
    }

    private func acquire() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
