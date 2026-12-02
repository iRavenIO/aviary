import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Testing

@testable import AviaryCredentials

/// A `SecretStore` that runs a hook before each write, then passes the call on.
final class HookedSecretStore: SecretStore, @unchecked Sendable {
    private let inner: InMemorySecretStore
    private let lock = NSLock()
    private var hook: (@Sendable (Secret) -> Void)?

    init(inner: InMemorySecretStore) { self.inner = inner }

    var beforeWrite: (@Sendable (Secret) -> Void)? {
        get { lock.withLock { hook } }
        set { lock.withLock { hook = newValue } }
    }

    func read(slot: SlotName) throws -> Secret? { try inner.read(slot: slot) }

    func write(slot: SlotName, secret: Secret) throws {
        beforeWrite?(secret)
        try inner.write(slot: slot, secret: secret)
    }

    @discardableResult func delete(slot: SlotName) throws -> Bool {
        try inner.delete(slot: slot)
    }

    func storedSlots() throws -> [SlotName] { try inner.storedSlots() }
}

@Suite struct CredentialStoreTests {
    /// A database in a fresh temporary home, never the real data folder.
    private struct Fixture {
        let home: URL
        let database: AviaryDatabase
        let secrets = InMemorySecretStore()
        /// Wraps `secrets`; the store under test goes through it.
        let hooked: HookedSecretStore
        let store: CredentialStore
        let slot: SlotName

        init() throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "aviary-credentials-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            database = try AviaryDatabase(folder: DataFolder.open(home: home))
            let clock = Clock()
            hooked = HookedSecretStore(inner: secrets)
            store = CredentialStore(database: database, secrets: hooked, now: clock.tick)
            slot = try SlotName("anthropic")
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        func set(_ text: String = secretMarker) async throws {
            try await store.set(
                slot: slot, label: "Anthropic",
                kind: .header(name: "x-api-key", format: "{secret}"),
                hosts: ["api.anthropic.com"], secret: Secret(text: text))
        }

        func rowCount() async throws -> Int {
            try await database.read {
                try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM credentials") ?? 0
            }
        }

        func storedText() throws -> String? {
            try secrets.read(slot: slot).map {
                $0.withBytes { String(decoding: $0, as: UTF8.self) }
            }
        }

        /// The label of the row, or nil when there is none.
        func label() async throws -> String? {
            try await database.read {
                try String.fetchOne(
                    $0, sql: "SELECT label FROM credentials WHERE id = ?",
                    arguments: [slot.rawValue])
            }
        }

        /// Makes every database change of `operation` fail for a row with `label`, a plain
        /// test word (SQLite allows no bound value in a trigger).
        func breakDatabase(_ operation: String, whenLabel label: String) async throws {
            let row = operation == "DELETE" ? "OLD" : "NEW"
            try await database.write {
                try $0.execute(
                    sql: """
                        CREATE TRIGGER break_\(operation.lowercased()) BEFORE \(operation)
                        ON credentials WHEN \(row).label = '\(label)'
                        BEGIN SELECT RAISE(ABORT, 'broken for the test'); END
                        """)
            }
        }

        /// Makes the next database change of `operation` (INSERT, UPDATE or DELETE) fail.
        func breakDatabase(_ operation: String) async throws {
            try await database.write {
                try $0.execute(
                    sql: """
                        CREATE TRIGGER break_\(operation.lowercased()) BEFORE \(operation)
                        ON credentials BEGIN SELECT RAISE(ABORT, 'broken for the test'); END
                        """)
            }
        }
    }

    /// Starts the racing `set` once and keeps its task.
    private final class Racer: @unchecked Sendable {
        private let lock = NSLock()
        private var started = false
        private var taskValue: Task<Void, any Error>?
        var task: Task<Void, any Error>? {
            get { lock.withLock { taskValue } }
            set { lock.withLock { taskValue = newValue } }
        }
        func start() -> Bool {
            lock.withLock {
                defer { started = true }
                return !started
            }
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: EpochMicroseconds = 1_000
        func tick() -> EpochMicroseconds {
            lock.withLock {
                value += 1
                return value
            }
        }
    }

    @discardableResult private func expectFailure(
        _ body: () async throws -> Void, sourceLocation: SourceLocation = #_sourceLocation
    ) async -> AviaryError? {
        do {
            try await body()
            Issue.record("did not fail", sourceLocation: sourceLocation)
            return nil
        } catch {
            expectNoMarker(in: error, sourceLocation: sourceLocation)
            #expect(error is AviaryError, sourceLocation: sourceLocation)
            return error as? AviaryError
        }
    }

    // MARK: Normal use

    @Test func setListReadRemove() async throws {
        let f = try Fixture()
        try await f.set()
        let listed = try await f.store.list()
        #expect(listed.count == 1)
        #expect(listed[0].name == f.slot)
        #expect(listed[0].kind == .header(name: "x-api-key", format: "{secret}"))
        #expect(listed[0].hosts == ["api.anthropic.com"])
        #expect(listed[0].lastUsedAt == nil)
        expectNoMarker(in: listed)

        let (slot, secret) = try await f.store.readForRun(slot: f.slot)
        #expect(secret.constantTimeEquals(try Secret(text: secretMarker)))
        #expect(slot.lastUsedAt != nil)
        expectNoMarker(in: slot)
        #expect(try await f.store.list()[0].lastUsedAt == slot.lastUsedAt)

        try await f.store.remove(slot: f.slot)
        #expect(try await f.store.list().isEmpty)
        #expect(f.secrets.slots.isEmpty)
        await f.remove()
    }

    @Test func theDatabaseNeverHoldsTheSecret() async throws {
        let f = try Fixture()
        try await f.set()
        let rows = try await f.database.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM credentials").map { "\($0)" }
        }
        #expect(!rows.isEmpty)
        #expect(!rows.joined().contains(secretMarker))
        await f.remove()
    }

    @Test func replaceKeepsCreatedAtAndSwapsTheSecret() async throws {
        let f = try Fixture()
        try await f.set("first-value")
        let created = try await f.store.list()[0].createdAt
        try await f.store.set(
            slot: f.slot, label: "Renamed", kind: .basicAuth, hosts: [],
            secret: Secret(text: "second-value"))
        let listed = try await f.store.list()
        #expect(listed.count == 1)
        #expect(listed[0].createdAt == created)
        #expect(listed[0].label == "Renamed")
        #expect(listed[0].kind == .basicAuth)
        #expect(try f.storedText() == "second-value")
        await f.remove()
    }

    // MARK: Consistency when the secret store fails

    @Test func setLeavesNoRecordWhenTheSecretWriteFails() async throws {
        let f = try Fixture()
        f.secrets.failures = .init(write: true)
        await expectFailure { try await f.set() }
        #expect(try await f.rowCount() == 0)
        await f.remove()
    }

    @Test func replaceKeepsTheOldRecordWhenTheSecretWriteFails() async throws {
        let f = try Fixture()
        try await f.set("old-value")
        f.secrets.failures = .init(write: true)
        await expectFailure {
            try await f.store.set(
                slot: f.slot, label: "New", kind: .basicAuth, hosts: [],
                secret: Secret(text: secretMarker))
        }
        f.secrets.failures = .init()
        #expect(try await f.store.list()[0].label == "Anthropic")
        #expect(try f.storedText() == "old-value")
        await f.remove()
    }

    @Test func removeKeepsTheRecordWhenTheSecretDeleteFails() async throws {
        let f = try Fixture()
        try await f.set()
        f.secrets.failures = .init(delete: true)
        await expectFailure { try await f.store.remove(slot: f.slot) }
        f.secrets.failures = .init()
        #expect(try await f.rowCount() == 1)
        #expect(try f.storedText() == secretMarker)
        await f.remove()
    }

    @Test func aFailedSecretReadChangesNothing() async throws {
        let f = try Fixture()
        try await f.set("old-value")
        f.secrets.failures = .init(read: true)
        await expectFailure { try await f.set() }
        await expectFailure { try await f.store.remove(slot: f.slot) }
        let error = await expectFailure { _ = try await f.store.readForRun(slot: f.slot) }
        #expect(error?.code == .internal)
        f.secrets.failures = .init()
        #expect(try await f.rowCount() == 1)
        #expect(try f.storedText() == "old-value")
        #expect(try await f.store.list()[0].lastUsedAt == nil)
        await f.remove()
    }

    // MARK: Consistency when the database fails

    @Test func setRemovesTheNewSecretWhenTheRecordFails() async throws {
        let f = try Fixture()
        try await f.breakDatabase("INSERT")
        await expectFailure { try await f.set() }
        #expect(try await f.rowCount() == 0)
        #expect(f.secrets.slots.isEmpty)
        await f.remove()
    }

    @Test func replacePutsTheOldSecretBackWhenTheRecordFails() async throws {
        let f = try Fixture()
        try await f.set("old-value")
        try await f.breakDatabase("UPDATE")
        await expectFailure { try await f.set(secretMarker) }
        #expect(try f.storedText() == "old-value")
        #expect(try await f.store.list()[0].label == "Anthropic")
        await f.remove()
    }

    @Test func removePutsTheSecretBackWhenTheRecordFails() async throws {
        let f = try Fixture()
        try await f.set()
        try await f.breakDatabase("DELETE")
        await expectFailure { try await f.store.remove(slot: f.slot) }
        #expect(try await f.rowCount() == 1)
        #expect(try f.storedText() == secretMarker)
        await f.remove()
    }

    @Test func aFailedUndoSaysSoWithoutTheSecret() async throws {
        let f = try Fixture()
        try await f.breakDatabase("INSERT")
        // The write passes; the undo (a delete) fails.
        f.secrets.failures = .init(delete: true)
        let error = await expectFailure { try await f.set() }
        #expect(error?.code == .internal)
        #expect(error?.message.contains("could not be put back") == true)
        await f.remove()
    }

    // MARK: The undo never overwrites a newer change (ruling G19, A-4)

    /// Fails a replace in the database. While its undo writes the old secret back, a second
    /// `set` is started and given up to two seconds to finish. With the undo outside the
    /// transaction, that second `set` commits first and the undo then puts the old secret
    /// under its row. With the undo inside, the second `set` waits and wins cleanly.
    @Test func aRacingSetIsNeverOverwrittenByTheUndo() async throws {
        let f = try Fixture()
        try await f.set("old-value")
        try await f.breakDatabase("UPDATE", whenLabel: "Broken")
        let racer = Racer()
        let store = f.store
        let slot = f.slot
        f.hooked.beforeWrite = { secret in
            guard secret.constantTimeEquals(try! Secret(text: "old-value")), racer.start() else {
                return
            }
            let done = DispatchSemaphore(value: 0)
            racer.task = Task {
                defer { done.signal() }
                try await store.set(
                    slot: slot, label: "Racer", kind: .basicAuth, hosts: [],
                    secret: Secret(text: "racer-value"))
            }
            _ = done.wait(timeout: .now() + 2)
        }
        await expectFailure {
            try await f.store.set(
                slot: f.slot, label: "Broken", kind: .basicAuth, hosts: [],
                secret: Secret(text: secretMarker))
        }
        f.hooked.beforeWrite = nil
        try await racer.task?.value
        #expect(racer.task != nil)
        #expect(try await f.label() == "Racer")
        #expect(try f.storedText() == "racer-value")
        await f.remove()
    }

    /// Many replaces race, one in three failing in the database. Afterwards the row and the
    /// secret store still belong to the same change.
    @Test func racingChangesLeaveTheTableAndTheStoreAgreeing() async throws {
        let f = try Fixture()
        try await f.breakDatabase("INSERT", whenLabel: "broken")
        try await f.breakDatabase("UPDATE", whenLabel: "broken")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<60 {
                let label = index % 3 == 0 ? "broken" : "label-\(index)"
                group.addTask {
                    try? await f.store.set(
                        slot: f.slot, label: label, kind: .basicAuth, hosts: [],
                        secret: Secret(text: "value-\(label)"))
                }
            }
            try await group.waitForAll()
        }
        let label = try #require(try await f.label())
        #expect(label != "broken")
        #expect(try f.storedText() == "value-\(label)")
        await f.remove()
    }

    @Test func aFailedRemoveLeavesTheTableAndTheStoreAgreeing() async throws {
        let f = try Fixture()
        try await f.set()
        try await f.breakDatabase("DELETE", whenLabel: "Anthropic")
        await expectFailure { try await f.store.remove(slot: f.slot) }
        #expect(try await f.label() == "Anthropic")
        #expect(try f.storedText() == secretMarker)
        await f.remove()
    }

    // MARK: Missing slots and bad input

    @Test func readForRunNeedsTheRecordAndTheSecret() async throws {
        let f = try Fixture()
        #expect(
            await expectFailure { _ = try await f.store.readForRun(slot: f.slot) }?.code
                == .credentialMissing)
        try f.secrets.write(slot: f.slot, secret: Secret(text: secretMarker))
        #expect(
            await expectFailure { _ = try await f.store.readForRun(slot: f.slot) }?.code
                == .credentialMissing)
        try f.secrets.delete(slot: f.slot)
        try await f.set()
        try f.secrets.delete(slot: f.slot)
        #expect(
            await expectFailure { _ = try await f.store.readForRun(slot: f.slot) }?.code
                == .credentialMissing)
        #expect(try await f.store.list()[0].lastUsedAt == nil)
        await f.remove()
    }

    @Test func removeOfAnUnknownSlotIsNotFound() async throws {
        let f = try Fixture()
        #expect(await expectFailure { try await f.store.remove(slot: f.slot) }?.code == .notFound)
        await f.remove()
    }

    @Test func removeCleansUpAnOrphanSecret() async throws {
        let f = try Fixture()
        try f.secrets.write(slot: f.slot, secret: Secret(text: secretMarker))
        try await f.store.remove(slot: f.slot)
        #expect(f.secrets.slots.isEmpty)
        await f.remove()
    }

    @Test(arguments: [
        ("", ["api.anthropic.com"]), ("bad\nlabel", ["api.anthropic.com"]),
        (String(repeating: "l", count: 129), ["api.anthropic.com"]),
        ("ok", ["API.anthropic.com"]), ("ok", ["api.anthropic.com/path"]), ("ok", [""]),
        ("ok", ["a\r\nb"]), ("ok", Array(repeating: "a.com", count: 33)),
        ("ok", [String(repeating: "a", count: 254)]),
        // The policy host rules (ruling G19, A-8).
        ("ok", ["."]), ("ok", ["-"]), ("ok", ["a..b"]), ("ok", ["-a.com"]), ("ok", ["a-.com"]),
        ("ok", ["a.com."]), ("ok", [".a.com"]), ("ok", ["127.0.0.1"]), ("ok", ["127.1"]),
        ("ok", ["2130706433"]), ("ok", ["0x7f000001"]), ("ok", ["a.0x1f"]),
        ("ok", ["localhost"]), ("ok", ["api.localhost"]), ("ok", ["*.anthropic.com"]),
        ("ok", ["*"]), ("ok", ["[::1]"]), ("ok", ["a_b.com"]), ("ok", ["b\u{FC}cher.de"]),
        ("ok", [String(repeating: "a", count: 64) + ".com"]),
        ("ok", ["api.anthropic.com", "a..b"]), ("ok", [secretMarker]),
    ])
    func refusesBadLabelsAndHosts(label: String, hosts: [String]) async throws {
        let f = try Fixture()
        await expectFailure {
            try await f.store.set(
                slot: f.slot, label: label, kind: .basicAuth, hosts: hosts,
                secret: Secret(text: secretMarker))
        }
        #expect(try await f.rowCount() == 0)
        #expect(f.secrets.slots.isEmpty)
        await f.remove()
    }

    @Test(arguments: [
        "api.anthropic.com", "a", "a-b.c-d.com", "xn--bcher-kva.de", "0x.com", "a.0xg",
        "a.b1", "localhost.com", "mylocalhost", String(repeating: "a", count: 63) + ".com",
    ])
    func acceptsPolicyHosts(host: String) async throws {
        let f = try Fixture()
        try await f.store.set(
            slot: f.slot, label: "ok", kind: .basicAuth, hosts: [host],
            secret: Secret(text: secretMarker))
        #expect(try await f.store.list()[0].hosts == [host])
        await f.remove()
    }

    @Test func storesTheHeaderNameInLowerCase() async throws {
        let f = try Fixture()
        try await f.store.set(
            slot: f.slot, label: "ok", kind: .header(name: "X-Api-Key", format: "Bearer {secret}"),
            hosts: [], secret: Secret(text: secretMarker))
        #expect(
            try await f.store.list()[0].kind
                == .header(name: "x-api-key", format: "Bearer {secret}"))
        let header = try await f.database.read {
            try String.fetchOne($0, sql: "SELECT header FROM credentials")
        }
        #expect(header == "x-api-key")
        await f.remove()
    }

    @Test func refusesABadKindBeforeTouchingAnything() async throws {
        let f = try Fixture()
        await expectFailure {
            try await f.store.set(
                slot: f.slot, label: "x", kind: .header(name: "x\r\ny", format: "{secret}"),
                hosts: [], secret: Secret(text: secretMarker))
        }
        #expect(try await f.rowCount() == 0)
        #expect(f.secrets.slots.isEmpty)
        await f.remove()
    }
}
