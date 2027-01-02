import AviaryKit
import AviaryRuns
import AviaryStorage
import AviaryTestSupport
import Foundation
import GRDB
import Synchronization
import Testing

@testable import aviaryd

/// The seal keys load off the start path with a time
/// limit, and `logKeys` gives the key store's keys, never the database's.
@Suite(.ownThreads) struct LiveLogSealsTests {
    /// A store that does not answer until it is released, as a Keychain waiting on a prompt.
    private final class HangingStore: SealKeyStore, Sendable {
        let inner = InMemorySealKeyStore()
        let gate = DispatchSemaphore(value: 0)

        func read(_ account: SealKeyAccount) throws -> Data? {
            gate.wait()
            gate.signal()
            return try inner.read(account)
        }

        func add(_ account: SealKeyAccount, _ data: Data) throws { try inner.add(account, data) }
    }

    private static func open() throws -> (AviaryDatabase, URL) {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-log-seals-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return (try AviaryDatabase(folder: DataFolder.open(home: home)), home)
    }

    /// Waits until `done` holds. The cap is generous so that load never fails the test.
    private static func wait(_ done: () -> Bool) async throws {
        for _ in 0..<1200 where !done() { try await Task.sleep(for: .milliseconds(50)) }
    }

    // Security negative: a store that never answers does not hold the start. The
    // holder goes to unavailable after the time limit, the install log says so, and keys that
    // come later still make it ready.
    @Test func aHangingKeychainDoesNotBlockAndKeysMayComeLate() async throws {
        let (database, home) = try Self.open()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = HangingStore()
        let holder = SealKeyHolder()
        let lines = Mutex<[String]>([])
        let task = SealKeyLoader.start(
            holder: holder, store: store, marks: InMemorySealMarkStore(), database: database,
            timeLimit: .milliseconds(100),
            log: { line in lines.withLock { $0.append(line) } })
        // `start` returned while the store still waits.
        if case .pending = holder.current {
        } else if case .unavailable = holder.current {
        } else {
            Issue.record("the keys cannot be ready while the store waits")
        }
        try await Self.wait {
            if case .unavailable = holder.current { return true }
            return false
        }
        guard case .unavailable(let reason) = holder.current else {
            Issue.record("the holder did not time out")
            return
        }
        #expect(reason.contains("did not answer"))
        var noted = 0
        for _ in 0..<1200 where noted == 0 {
            noted =
                try await database.read {
                    try Int.fetchOne(
                        $0, sql: "SELECT COUNT(*) FROM install_log WHERE kind = 'seal-unavailable'")
                } ?? 0
            if noted == 0 { try await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(noted == 1)
        store.gate.signal()
        await task.value
        #expect(holder.keys != nil)
        try await database.close()
    }

    /// A run that ended before the Keychain answered is sealed when it does.
    @Test func aRunThatEndedWhileTheKeysLoadedIsSealedWhenTheyCome() async throws {
        let (database, home) = try Self.open()
        defer { try? FileManager.default.removeItem(at: home) }
        let holder = SealKeyHolder()
        let records = StoredRunRecords(database: database, now: { 5 }, sealKeyHolder: holder)
        let run = RunID(generator: ULIDGenerator())
        try await database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO projects (id, path, name, configValid, createdAt)
                    VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                    """)
            try db.insertRun(
                Run(
                    id: run, projectId: "p-abc123", agentId: "claude-code", state: .queued,
                    cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                    guestUser: .agent, networkMode: .allowlist, changeApply: .manual))
        }
        try await records.move(run, to: .starting, startedAt: nil, endedAt: nil)
        try await records.move(run, to: .running, startedAt: 10, endedAt: nil)
        try await records.move(run, to: .completed, startedAt: nil, endedAt: 20)
        await records.recordRestart(run, "Continued in run x")
        #expect(try await database.read { try Seals.stored(runId: run.rawValue, in: $0) }.isEmpty)
        await SealKeyLoader.start(
            holder: holder, store: InMemorySealKeyStore(), marks: InMemorySealMarkStore(),
            database: database, log: { _ in }
        ).value
        let reply = try await LiveLogSeals(database: database, holder: holder)
            .exportRun(ExportRunRequest(runId: run.rawValue))
        let result = LogVerifier.verify(
            LogVerifier.Input(
                runId: run.rawValue,
                records: reply.records.map {
                    LogVerifier.Record(bytes: $0.bytes, hash: $0.hash, columns: $0.columns)
                }, seals: reply.seals,
                installLog: reply.installLog.map {
                    LogVerifier.InstallEntry(
                        id: $0.id, kind: $0.kind, runId: $0.runId, ts: $0.ts, body: $0.body,
                        hash: $0.hash, prevHash: $0.prevHash)
                }, installLogComplete: true, keys: reply.keys.trustedKeys(),
                deviceId: reply.deviceId))
        #expect(result.faults == [])
        #expect(result.sealedThrough == Int64(reply.records.count))
        try await database.close()
    }

    // Security negative: `logKeys` gives the holder's keys. A key someone
    // logged as `key-made` in the database is not among them.
    @Test func logKeysGivesTheStoreKeysNotTheDatabaseKeys() async throws {
        let (database, home) = try Self.open()
        defer { try? FileManager.default.removeItem(at: home) }
        let keys = try await SealKeys.prepare(store: InMemorySealKeyStore(), database: database)
        let forger = try SealKeys.loadOrCreate(from: InMemorySealKeyStore()).keys
        try await database.write { db in
            let key = forger.p384.verifyingKey
            try InstallLog.append(
                kind: .keyMade, runId: nil,
                body: .object([
                    "alg": .string(key.algorithm.rawValue), "key_id": .string(key.keyId),
                    "public_key": .string(key.rawRepresentation.base64EncodedString()),
                ]),
                in: db)
        }
        let seals = LiveLogSeals(database: database, keys: keys)
        let reply = try await seals.keys()
        #expect(reply.trustedKeys().map(\.keyId) == keys.verifyingKeys.map(\.keyId))
        #expect(!reply.keys.contains { $0.keyId == forger.p384.keyId })

        let pending = LiveLogSeals(database: database, holder: SealKeyHolder())
        await #expect(throws: AviaryError.self) { try await pending.keys() }
        await #expect(throws: AviaryError.self) { try await pending.reseal() }
        try await database.close()
    }
    // `exportRun` gives the keys of the key store that the log also names,
    // never a key only the database names; `noteExport` writes one `export` entry.
    @Test func exportRunGivesTrustedKeysAndNoteExportWritesAnEntry() async throws {
        let (database, home) = try Self.open()
        defer { try? FileManager.default.removeItem(at: home) }
        let keys = try await SealKeys.prepare(store: InMemorySealKeyStore(), database: database)
        let forger = try SealKeys.loadOrCreate(from: InMemorySealKeyStore()).keys
        try await database.write { db in
            let key = forger.p384.verifyingKey
            try InstallLog.append(
                kind: .keyMade, runId: nil,
                body: .object([
                    "alg": .string(key.algorithm.rawValue), "key_id": .string(key.keyId),
                    "public_key": .string(key.rawRepresentation.base64EncodedString()),
                ]),
                in: db)
        }
        let seals = LiveLogSeals(database: database, keys: keys)
        let reply = try await seals.exportRun(ExportRunRequest(runId: nil))
        #expect(reply.runId.isEmpty && reply.records.isEmpty)
        #expect(Set(reply.keys.keys.map(\.keyId)) == Set(keys.verifyingKeys.map(\.keyId)))
        #expect(reply.untrustedKeys == [forger.p384.keyId])
        await #expect(throws: AviaryError.self) {
            try await seals.exportRun(ExportRunRequest(runId: "run_none"))
        }
        await #expect(throws: AviaryError.self) {
            try await seals.noteExport(NoteExportRequest(runId: "run_none", fileSha384: "x"))
        }
        let pending = LiveLogSeals(database: database, holder: SealKeyHolder())
        let waiting = try await pending.exportRun(ExportRunRequest(runId: nil))
        #expect(waiting.keys.keys.isEmpty && waiting.keysNote != nil)
        try await database.close()
    }

    // An export asks for a fresh seal over the run's head; without keys it is refused.
    @Test func exportRunWithSealEndsSealed() async throws {
        let (database, home) = try Self.open()
        defer { try? FileManager.default.removeItem(at: home) }
        let keys = try await SealKeys.prepare(store: InMemorySealKeyStore(), database: database)
        let id = RunID(generator: ULIDGenerator())
        try await database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO projects (id, path, name, configValid, createdAt)
                    VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                    """)
            try db.insertRun(
                Run(
                    id: id, projectId: "p-abc123", agentId: "claude-code", state: .completed,
                    cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                    guestUser: .agent, networkMode: .allowlist, changeApply: .manual))
            for n in 0..<3 {
                try db.appendEvent(
                    Event(
                        runId: id, id: 0, ts: Int64(100 + n), kind: .net, source: .hostGateway,
                        trust: .host, summary: "e\(n)", status: .ok))
            }
        }
        let seals = LiveLogSeals(database: database, keys: keys)
        let plain = try await seals.exportRun(ExportRunRequest(runId: id.rawValue))
        #expect(plain.seals.isEmpty)
        let sealed = try await seals.exportRun(ExportRunRequest(runId: id.rawValue, seal: true))
        #expect(sealed.seals.count == 2)
        let last = try #require(sealed.records.last?.hash)
        let body = try Seal.verify(
            sealed.seals[0], policy: .hybrid, keys: keys.verifyingKeys)
        #expect(body.head == last && body.seq == 3)
        let pending = LiveLogSeals(database: database, holder: SealKeyHolder())
        await #expect(throws: AviaryError.self) {
            try await pending.exportRun(ExportRunRequest(runId: id.rawValue, seal: true))
        }
        try await database.close()
    }
}
