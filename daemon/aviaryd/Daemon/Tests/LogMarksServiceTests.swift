import AviaryChanges
import AviaryKit
import AviaryRuns
import AviaryStorage
import Foundation
import GRDB
import Synchronization
import Testing

@testable import aviaryd

/// The marks as the daemon loads and answers them. Every store is in memory.
@Suite struct LogMarksServiceTests {
    /// Holds the right only for one form, as the system does for a dialog that was answered.
    private struct FakeAuthorization: DeleteAuthorizationChecking {
        static let form = Data(repeating: 7, count: 32)
        func holdsRight(_ right: String, form: Data) -> Bool {
            right == DeleteRunRequest.adminRight && form == Self.form
        }
    }

    private struct World {
        let home: URL
        let database: AviaryDatabase
        let keys = InMemorySealKeyStore()
        let marks = InMemorySealMarkStore()
        let holder = SealKeyHolder()

        init() throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-log-marks-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            database = try AviaryDatabase(folder: DataFolder.open(home: home))
        }

        func load(retry: Duration? = nil) -> Task<Void, Never> {
            SealKeyLoader.start(
                holder: holder, store: keys, marks: marks, database: database, retry: retry,
                log: { _ in })
        }

        var service: LiveLogSeals {
            var service = LiveLogSeals(database: database, holder: holder)
            service.lock = ActionLock(checker: FakeAuthorization())
            return service
        }

        /// Takes away what the installation log got after entry `id`, as an older copy would.
        func cutBack(to id: Int64) async throws {
            try await database.write { db in
                for name in try String.fetchAll(
                    db, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger'")
                {
                    try db.execute(sql: "DROP TRIGGER \"\(name)\"")
                }
                try db.execute(sql: "DELETE FROM install_log WHERE id > ?", arguments: [id])
                try db.execute(sql: "DELETE FROM seals WHERE seq > ?", arguments: [id])
                try db.execute(
                    sql: "UPDATE sqlite_sequence SET seq = ? WHERE name = 'install_log'",
                    arguments: [id])
            }
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }
    }

    private static func refused() async throws -> World {
        let world = try World()
        await world.load().value
        _ = try await world.service.reseal()
        let keys = try #require(world.holder.keys)
        await keys.marks?.settle()
        try await world.cutBack(to: 2)
        await world.load().value
        return world
    }

    // Security negative: only an administrator's authorisation, which a dialog on the Mac gives,
    // is an answer. A request without one, with a wrong one, or with a claim in its place changes
    // nothing. That is all that the command line, a run or a gateway helper could send.
    @Test func nothingButTheDialogAcceptsAnOlderLog() async throws {
        let world = try await Self.refused()
        let service = world.service
        let shown = try await service.marks()
        #expect(shown.state == .refused && shown.refused.count == 1)
        let before = try await world.database.read { try InstallLog.entries(in: $0) }
        for form in [nil, Data(), Data(repeating: 1, count: 32), Data(repeating: 7, count: 33)] {
            await #expect(throws: AviaryError.self) {
                try await service.acceptRestore(
                    AcceptRestoreRequest(shown: shown.refused, authorization: form))
            }
        }
        #expect(try await world.database.read { try InstallLog.entries(in: $0) } == before)
        #expect(try await service.marks().state == .refused)
        #expect(
            !SystemDeleteAuthorization().holdsRight(
                DeleteRunRequest.adminRight, form: Data(repeating: 7, count: 32)))
        await world.remove()
    }

    @Test func anOlderLogIsNamedAndAcceptedWithTheDialog() async throws {
        let world = try await Self.refused()
        let service = world.service
        // `aviary log reseal` says where to confirm it, once.
        do {
            _ = try await service.reseal()
            Issue.record("an older log was sealed")
        } catch { #expect(error.message.contains("in the Aviary app, under Settings, Data")) }
        let entries = try await world.database.read { try InstallLog.entries(in: $0) }
        #expect(entries.last?.kind == .sealUnavailable)
        let shown = try await service.marks()
        let after = try await service.acceptRestore(
            AcceptRestoreRequest(shown: shown.refused, authorization: FakeAuthorization.form))
        #expect(after.state == .held && after.refused.isEmpty)
        #expect(try await service.reseal().sealed == 1)
        await world.remove()
    }

    // A Keychain that refuses the marks: no keys are handed out, so nothing is sealed unchecked.
    // It is asked again, and then sealing starts by itself.
    @Test func aKeychainThatRefusesTheMarksGivesNoSealsUntilItAnswers() async throws {
        let world = try World()
        world.marks.fail(SealMarkError.unavailable(-25308))
        await world.load().value
        guard case .unavailable(let reason) = world.holder.current else {
            Issue.record("the keys were handed out without the marks")
            return
        }
        #expect(reason.contains("-25308"))
        #expect(try await world.service.marks().state == .unavailable)
        await #expect(throws: AviaryError.self) { try await world.service.reseal() }
        let kinds = try await world.database.read { try InstallLog.entries(in: $0) }.map(\.kind)
        #expect(kinds.contains(.sealUnavailable) && !kinds.contains(.markMade))
        let task = world.load(retry: .milliseconds(10))
        world.marks.fail(nil)
        await task.value
        #expect(world.holder.keys?.marks != nil)
        #expect(try await world.service.marks().state == .held)
        await world.remove()
    }

    // What a run does while the log is refused is kept, and sealed once a person has accepted.
    @Test func aRunThatEndsWhileTheLogIsRefusedIsSealedAfterTheConfirmation() async throws {
        let world = try await Self.refused()
        let database = world.database
        let run = RunID(generator: ULIDGenerator())
        let records = StoredRunRecords(database: database, sealKeyHolder: world.holder)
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
        #expect(try await database.read { try Seals.stored(runId: run.rawValue, in: $0) }.isEmpty)
        let events = try await database.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM events") ?? 0
        }
        #expect(events > 1)
        let shown = try await world.service.marks()
        _ = try await world.service.acceptRestore(
            AcceptRestoreRequest(shown: shown.refused, authorization: FakeAuthorization.form))
        #expect(
            try await database.read { try Seals.stored(runId: run.rawValue, in: $0) }.count == 1)
        await world.remove()
    }
}
