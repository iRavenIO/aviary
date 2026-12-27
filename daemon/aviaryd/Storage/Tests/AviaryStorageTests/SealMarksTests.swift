import AviaryKit
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryStorage

/// The marks of the newest sealed heads (record contract). Keys and
/// marks are in memory; no test touches the Keychain.
@Suite struct SealMarksTests {
    struct Fixture {
        let home: URL
        let database: AviaryDatabase
        let store: InMemorySealMarkStore
        let keyStore: InMemorySealKeyStore
        var keys: SealKeys
        var marks: SealMarks { keys.marks! }

        init(
            home: URL? = nil, store: InMemorySealMarkStore = InMemorySealMarkStore(),
            keyStore: InMemorySealKeyStore = InMemorySealKeyStore(),
            retry: Duration = .milliseconds(5), marked: Bool = true
        ) async throws {
            self.home = try home ?? makeTemporaryHome()
            self.store = store
            self.keyStore = keyStore
            database = try AviaryDatabase(folder: DataFolder.open(home: self.home))
            keys = try await SealKeys.prepare(store: keyStore, database: database)
            if marked {
                keys.marks = try await SealMarks.load(
                    store: store, database: database, retry: retry)
            }
            let ready = keys
            database.lateSealer.set(keys: { .ready(ready) }, now: { 900 })
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        /// The daemon stops and starts again over the same folder and Keychain.
        func restart(home: URL? = nil) async throws -> Fixture {
            await marks.settle()
            try await database.close()
            return try await Fixture(home: home ?? self.home, store: store, keyStore: keyStore)
        }

        func run(events: Int) async throws -> String {
            let id = RunID(generator: ULIDGenerator())
            try await database.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO projects (id, path, name, configValid, createdAt)
                        VALUES ('p-abc123', '/work/p', 'p', 1, 5) ON CONFLICT (id) DO NOTHING
                        """)
                try db.insertRun(
                    Run(
                        id: id, projectId: "p-abc123", agentId: "claude-code", state: .running,
                        cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                        guestUser: .agent, networkMode: .allowlist, changeApply: .manual))
            }
            try await add(id.rawValue, events)
            return id.rawValue
        }

        func add(_ run: String, _ events: Int, _ text: String = "e") async throws {
            try await database.write { db in
                for n in 0..<events { try Self.event(run, "\(text)\(n)", in: db) }
            }
        }

        static func event(_ run: String, _ text: String, in db: GRDB.Database) throws {
            try db.appendEvent(
                Event(
                    runId: RunID(rawValue: run)!, id: 0, ts: 100, kind: .net,
                    source: .hostGateway, trust: .host, summary: text, status: .ok))
        }

        @discardableResult
        func seal(_ run: String?, marks: Bool = true) async throws -> StoredSeal? {
            var keys = keys
            if !marks { keys.marks = nil }
            let seal = try await database.write { [keys] db in
                if let run { return try Seals.sealRun(run, keys: keys, ts: 1, in: db) }
                return try Seals.sealInstall(keys: keys, ts: 1, in: db)
            }
            await self.marks.settle()
            return seal
        }

        /// The end of a run as the daemon writes it: state, `run-head`, both seals.
        func end(_ run: String) async throws {
            let keys = keys
            try await database.write { db in
                try db.updateRunState(
                    id: RunID(rawValue: run)!, to: .completed, startedAt: nil, endedAt: 500)
                try InstallLog.appendRunHead(
                    runId: run, state: "completed", startedAt: nil, endedAt: 500, in: db)
                _ = try Seals.sealRun(run, keys: keys, ts: 500, in: db)
                _ = try Seals.sealInstall(keys: keys, ts: 500, in: db)
            }
            await marks.settle()
        }

        /// What somebody with the disk and without the keys does: takes the seals of
        /// the run away and writes its records again, all links right.
        func rewrite(_ run: String, installSeals: Bool = false) async throws {
            try await database.write { db in
                try Self.dropTriggers(in: db)
                try db.execute(sql: "DELETE FROM seals WHERE runId = ?", arguments: [run])
                if installSeals { try db.execute(sql: "DELETE FROM seals WHERE scope = 'install'") }
                let count =
                    try Int.fetchOne(
                        db, sql: "SELECT COUNT(*) FROM events WHERE runId = ?", arguments: [run])
                    ?? 0
                try db.execute(sql: "DELETE FROM events WHERE runId = ?", arguments: [run])
                try db.execute(
                    sql: "UPDATE runs SET chainHead = NULL WHERE id = ?", arguments: [run])
                for n in 0..<count { try Self.event(run, "forged \(n)", in: db) }
            }
        }

        /// Writes the installation log again from entry `id` on, all links right.
        func rewriteInstall(from id: Int64, dropSeals: Bool = true) async throws {
            try await database.write { db in
                try Self.dropTriggers(in: db)
                if dropSeals { try db.execute(sql: "DELETE FROM seals WHERE scope = 'install'") }
                let rows = try Row.fetchAll(
                    db, sql: "SELECT * FROM install_log WHERE id >= ? ORDER BY id",
                    arguments: [id])
                try db.execute(sql: "DELETE FROM install_log WHERE id >= ?", arguments: [id])
                try db.execute(
                    sql: "UPDATE sqlite_sequence SET seq = ? WHERE name = 'install_log'",
                    arguments: [id - 1])
                for row in rows {
                    let old = try CanonicalJSON.parseStrict(row["body"])
                    guard case .object(var members) = old else { continue }
                    if (row["id"] as Int64) == id { members["reason"] = .string("forged") }
                    try InstallLog.append(
                        kind: InstallLogKind(rawValue: row["kind"])!, runId: row["run_id"],
                        body: .object(members), ts: row["ts"], in: db)
                }
            }
        }

        static func dropTriggers(in db: GRDB.Database) throws {
            for name in try String.fetchAll(
                db, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger'")
            {
                try db.execute(sql: "DROP TRIGGER \"\(name)\"")
            }
        }

        func kinds() async throws -> [InstallLogKind] {
            try await database.read { try InstallLog.entries(in: $0) }.map(\.kind)
        }

        func refusals() async throws -> [SealMarkRefusal] {
            let marks = marks
            return try await database.read { try marks.refusals(in: $0) }
        }

        func accept(_ shown: [SealMarkRefusal]? = nil) async throws {
            let present = try await refusals()
            try await marks.accept(shown ?? present, keys: keys, ts: 700, database: database)
        }
    }

    private static func isRefusal(_ error: any Error) -> Bool {
        (error as? SealWriteError)?.isMarkRefusal == true
    }

    private static func isChange(_ error: any Error) -> Bool {
        if case .historyChanged? = error as? SealWriteError { return true }
        return false
    }

    // MARK: 1. Every way to seal

    // Security negative (fault J): seals taken away and all records written again.
    // Without a mark the daemon signs it, which is what it did up to now.
    @Test func aRewriteBehindARemovedSealIsNotSealed() async throws {
        let f = try await Fixture()
        let run = try await f.run(events: 3)
        try await f.seal(run)
        try await f.rewrite(run)
        #expect(try await f.seal(run, marks: false) != nil)
        try await f.rewrite(run)
        await #expect(performing: { try await f.seal(run) }, throws: Self.isRefusal)
        // Not after a new start of the daemon either: the mark is in the store.
        let g = try await f.restart()
        await #expect(performing: { try await g.seal(run) }, throws: Self.isRefusal)
        await g.remove()
    }

    @Test func aRewrittenInstallationLogIsNotSealed() async throws {
        let f = try await Fixture()
        try await f.seal(nil)
        try await f.rewriteInstall(from: 1)
        #expect(try await f.seal(nil, marks: false) != nil)
        try await f.rewriteInstall(from: 1)
        await #expect(performing: { try await f.seal(nil) }, throws: Self.isRefusal)
        // No run is sealed over such a log: the heads of the ended runs stand in it.
        let run = try await f.run(events: 1)
        await #expect(performing: { try await f.seal(run) }, throws: Self.isRefusal)
        await f.remove()
    }

    // The mark also binds when a newer seal is still there and its records were rewritten.
    @Test func recordsBetweenTheMarkAndTheNewestSealAreChecked() async throws {
        let f = try await Fixture()
        let run = try await f.run(events: 2)
        try await f.seal(run)
        try await f.add(run, 2)
        try await f.seal(run, marks: false)
        try await f.add(run, 1)
        try await f.database.write { db in
            try Fixture.dropTriggers(in: db)
            try db.execute(
                sql: "UPDATE events SET canonical = x'7b7d' WHERE runId = ? AND id = 3",
                arguments: [run])
        }
        await #expect(performing: { try await f.seal(run) }, throws: Self.isChange)
        await f.remove()
    }

    @Test func anEndedRunIsHeldAgainstItsRunHead() async throws {
        let f = try await Fixture()
        let run = try await f.run(events: 3)
        try await f.seal(run)
        #expect(f.marks.book?.runs.count == 1)
        try await f.end(run)
        // Its own mark is gone, so the number of marks follows the live runs.
        #expect(f.marks.book?.runs.isEmpty == true)
        #expect(f.store.writes > 0)
        try await f.rewrite(run)
        await #expect(performing: { try await f.seal(run) }, throws: Self.isChange)
        // A late write: stored, not sealed.
        try await f.add(run, 1, "late")
        let seals = try await f.database.read { try Seals.stored(runId: run, in: $0) }
        #expect(seals.isEmpty)
        // `aviary log reseal` skips it with the reason and seals the rest.
        let result = try await Seals.resealAll(keys: f.keys, ts: 9, database: f.database)
        #expect(result.skipped.map(\.runId) == [run] && result.installSkipped == nil)
        await f.remove()
    }

    // The entry that holds the head is rewritten with the run, links right: the mark of the
    // installation log covers it. Left with a gap: the log no longer holds from there on.
    @Test func aRewrittenRunHeadDoesNotHelp() async throws {
        let f = try await Fixture()
        let run = try await f.run(events: 3)
        try await f.end(run)
        try await f.rewrite(run, installSeals: true)
        try await f.database.write { db in
            try Fixture.dropTriggers(in: db)
            try db.execute(sql: "DELETE FROM install_log WHERE kind = 'run-head'")
            try db.execute(sql: "UPDATE runs SET state = 'running' WHERE id = ?", arguments: [run])
        }
        await #expect(performing: { try await f.seal(run) }, throws: { _ in true })
        let seals = try await f.database.read { try Seals.stored(runId: run, in: $0) }
        #expect(seals.isEmpty)
        await f.remove()
    }

    // The entry is taken out of the middle and the log goes on after it, so its mark still fits.
    @Test func aRunHeadTakenOutOfTheMiddleIsNoticed() async throws {
        let f = try await Fixture()
        let run = try await f.run(events: 3)
        try await f.end(run)
        let other = try await f.run(events: 1)
        try await f.end(other)
        try await f.rewrite(run)
        try await f.database.write { db in
            try Fixture.dropTriggers(in: db)
            try db.execute(
                sql: "DELETE FROM install_log WHERE kind = 'run-head' AND run_id = ?",
                arguments: [run])
            try db.execute(sql: "UPDATE runs SET state = 'running' WHERE id = ?", arguments: [run])
        }
        await #expect(performing: { try await f.seal(run) }, throws: Self.isChange)
        await f.remove()
    }

    @Test func aLiveRunThatWasTakenAwayStopsTheInstallationSeal() async throws {
        let f = try await Fixture()
        let run = try await f.run(events: 3)
        try await f.seal(run)
        try await f.database.write { db in
            try Fixture.dropTriggers(in: db)
            for table in ["events", "seals"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE runId = ?", arguments: [run])
            }
            try db.execute(sql: "DELETE FROM runs WHERE id = ?", arguments: [run])
            try InstallLog.append(kind: .loss, runId: nil, body: .object([:]), in: db)
        }
        await #expect(performing: { try await f.seal(nil) }, throws: Self.isRefusal)
        await f.remove()
    }

    @Test func aDeletedRunLeavesNoMarkAndARewrittenOneIsNamed() async throws {
        let f = try await Fixture()
        let (good, bad) = (try await f.run(events: 2), try await f.run(events: 2))
        try await f.end(good)
        try await f.end(bad)
        try await f.rewrite(bad)
        let folder = try DataFolder.open(home: f.home)
        let delete = RunDelete(
            database: f.database, store: BlobStore(folder: folder), data: folder)
        for run in [good, bad] {
            _ = try await delete.delete(RunID(rawValue: run)!, authorisedBy: "admin", at: 600)
        }
        #expect(try await f.seal(nil) != nil)
        let named = try await f.database.read { try InstallLog.entries(in: $0) }
            .filter { $0.kind == .sealUnavailable }
        #expect(named.map(\.runId) == [bad])
        #expect(f.marks.book?.runs.isEmpty == true)
        await f.remove()
    }

    @Test func honestWorkIsSealedAllTheWay() async throws {
        var f = try await Fixture()
        for _ in 0..<3 {
            let run = try await f.run(events: 2)
            #expect(try await f.seal(run) != nil)
            try await f.add(run, 2)
            #expect(try await f.seal(run) != nil)
            try await f.end(run)
            try await f.add(run, 1, "late")
            #expect(try await f.refusals().isEmpty)
            let last = try await f.database.read { db in
                (try Seals.runHead(run, in: db), try Seals.lastSealed(runId: run, in: db))
            }
            #expect(last.0 == last.1)
            f = try await f.restart()
        }
        let result = try await Seals.resealAll(keys: f.keys, ts: 9, database: f.database)
        #expect(result.sealed == 4 && result.skipped.isEmpty && result.installSkipped == nil)
        #expect(try await f.kinds().filter { $0 == .markMade }.count == 1)
        await f.remove()
    }

    @Test func marksAreBounded() async throws {
        let head = SealHead(head: InstallLog.genesis, seq: .max)
        var book = SealMarkBook(deviceId: UUID().uuidString, install: head, from: head)
        for _ in 0..<SealMarkBook.maxRuns {
            book.runs[RunID(generator: ULIDGenerator()).rawValue] = head
        }
        let full = try book.encoded()
        #expect(full.count <= SealMarkBook.maxBytes)
        #expect(try SealMarkBook.read(full, device: book.deviceId) == book)
        #expect(try SealMarkBook.read(full, device: "other") == nil)
        book.runs[RunID(generator: ULIDGenerator()).rawValue] = head
        let over = try book.encoded()
        #expect(try SealMarkBook.read(over, device: book.deviceId) == nil)
    }

    // MARK: 2. The store refuses, and a stop on the way

    // Keychain locked at a seal: the seal stands, memory still holds the next one, the fault has
    // its name, and the store gets the newest mark as soon as it takes one.
    @Test func aStoreThatRefusesAMarkIsNamedAndTriedAgain() async throws {
        let f = try await Fixture(retry: .milliseconds(20))
        let run = try await f.run(events: 2)
        f.store.fail(SealMarkError.unavailable(-25308))
        #expect(try await f.seal(run) != nil)
        #expect(f.marks.storeFault?.contains("-25308") == true)
        try await f.rewrite(run)
        await #expect(performing: { try await f.seal(run) }, throws: Self.isRefusal)
        f.store.fail(nil)
        for _ in 0..<1200 where f.marks.storeFault != nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let device = f.marks.deviceId
        let stored = try #require(f.store[device])
        let read = try SealMarkBook.read(stored, device: device)
        #expect(read == f.marks.book)
        await f.remove()
    }

    @Test func marksThatCannotBeReadGiveNoSealsAndNoFirstMark() async throws {
        let f = try await Fixture()
        try await f.seal(nil)
        f.store.fail(SealMarkError.unavailable(-25308))
        await #expect(throws: SealMarkError.unavailable(-25308)) {
            try await SealMarks.load(store: f.store, database: f.database)
        }
        f.store.fail(nil)
        f.store[f.marks.deviceId] = Data(#"{"schema":"aviary-marks/v2"}"#.utf8)
        await #expect(throws: SealMarkError.newer("aviary-marks/v2")) {
            try await SealMarks.load(store: f.store, database: f.database)
        }
        await f.remove()
    }

    // A stop after the seal's commit and before the mark is written.
    @Test func aStopBetweenSealAndMarkIsNoFault() async throws {
        let f = try await Fixture()
        let run = try await f.run(events: 2)
        try await f.seal(run)
        let old = f.store[f.marks.deviceId]
        try await f.add(run, 2)
        try await f.seal(run)
        try await f.seal(nil)
        let other = try await f.run(events: 1)
        try await f.seal(other)
        try await f.end(run)
        await f.marks.settle()
        f.store[f.marks.deviceId] = old
        let g = try await f.restart()
        #expect(try await g.refusals().isEmpty)
        try await g.add(other, 1)
        #expect(try await g.seal(other) != nil)
        try await g.database.write { db in
            try InstallLog.append(kind: .loss, runId: nil, body: .object([:]), in: db)
        }
        #expect(try await g.seal(nil) != nil)
        #expect(g.marks.book?.runs.keys.sorted() == [other])
        await g.remove()
    }

    // The other order: a transaction that is rolled back moves no mark, so none is ever ahead.
    @Test func aRolledBackSealMovesNoMark() async throws {
        struct Stop: Error {}
        let f = try await Fixture()
        let run = try await f.run(events: 2)
        let keys = f.keys
        let before = f.marks.book
        await #expect(throws: Stop.self) {
            try await f.database.write { db in
                _ = try Seals.sealRun(run, keys: keys, ts: 1, in: db)
                throw Stop()
            }
        }
        try await f.database.write { db in
            try? db.inSavepoint {
                _ = try Seals.sealRun(run, keys: keys, ts: 1, in: db)
                throw Stop()
            }
        }
        await f.marks.settle()
        #expect(f.marks.book == before)
        #expect(try await f.seal(run) != nil)
        await f.remove()
    }

    /// A store whose writes wait, as a Keychain that does not answer.
    private final class SlowStore: SealMarkStore, Sendable {
        let inner = InMemorySealMarkStore()
        let gate = DispatchSemaphore(value: 0)
        let hold = Mutex(false)

        func read(device: String) throws -> Data? { try inner.read(device: device) }

        func write(device: String, _ data: Data) throws {
            if hold.withLock({ $0 }) {
                gate.wait()
                gate.signal()
            }
            try inner.write(device: device, data)
        }
    }

    // Nothing that holds the database waits for the Keychain. With a wait this test would hang.
    @Test func aKeychainThatHangsHoldsNoRun() async throws {
        let f = try await Fixture(marked: false)
        let store = SlowStore()
        let marks = try await SealMarks.load(store: store, database: f.database)
        store.hold.withLock { $0 = true }
        var marked = f.keys
        marked.marks = marks
        let keys = marked
        let run = try await f.run(events: 1)
        for n in 0..<5 {
            try await f.add(run, 1, "n\(n)")
            let seal = try await f.database.write {
                try Seals.sealRun(run, keys: keys, ts: 1, in: $0)
            }
            #expect(seal != nil)
        }
        #expect(store.inner.writes == 1)
        store.gate.signal()
        await marks.settle()
        // Only the newest mark is written, not one for each seal.
        #expect(store.inner.writes < 6)
        #expect(marks.book?.runs[run]?.seq == 6)
        await f.remove()
    }

    // A measurement, not a check: what the marks add to a seal inside its transaction.
    @Test func theCostOfAMarkIsMeasured() async throws {
        let f = try await Fixture()
        let run = try await f.run(events: 1)
        for marked in [false, true, false, true] {
            var keys = f.keys
            if !marked { keys.marks = nil }
            let ready = keys
            var times: [Double] = []
            for _ in 0..<60 {
                try await f.add(run, 1)
                let spent = try await f.database.write { db -> Double in
                    let start = ContinuousClock.now
                    _ = try Seals.sealRun(run, keys: ready, ts: 1, in: db)
                    return (ContinuousClock.now - start) / .milliseconds(1)
                }
                times.append(spent)
            }
            times.sort()
            print("seal \(marked ? "with" : "without") marks: median \(times[30]) ms")
        }
        await f.remove()
    }

    // MARK: 3. The first mark

    // An upgrade: the log has seals and no mark. All of it is checked, and the entry says from
    // where on it is trusted.
    @Test func theFirstMarkIsTakenOverACheckedLogAndSaysSo() async throws {
        let f = try await Fixture(marked: false)
        let keys = f.keys
        try await f.database.write { _ = try Seals.sealInstall(keys: keys, ts: 1, in: $0) }
        let head = try await f.database.read { try Seals.installHead(in: $0) }
        let marks = try await SealMarks.load(store: f.store, database: f.database, ts: 77)
        #expect(marks.book?.install == head && marks.book?.from == nil)
        let entry = try #require(
            try await f.database.read { try InstallLog.entries(in: $0) }.last)
        #expect(entry.kind == .markMade && entry.ts == 77)
        let body = String(decoding: entry.body, as: UTF8.self)
        #expect(body.contains(head!.head) && body.contains(#""whole":true"#))
        await f.remove()
    }

    // A stop between the first mark and its entry is finished at the next start.
    @Test func aStopBetweenTheFirstMarkAndItsEntryIsFinished() async throws {
        let f = try await Fixture(marked: false)
        let device = try #require(
            try await f.database.read {
                try String.fetchOne($0, sql: "SELECT deviceId FROM installation")
            })
        let head = try #require(try await f.database.read { try Seals.installHead(in: $0) })
        try f.store.write(device: device, SealMarkBook(deviceId: device, install: head).encoded())
        let marks = try await SealMarks.load(store: f.store, database: f.database)
        #expect(try await f.kinds().last == .markMade)
        #expect(try await f.database.read { try marks.refusals(in: $0) }.isEmpty)
        await f.remove()
    }

    // An older fault that was sealed over before: such a Mac goes on, and the entry says it.
    @Test func anOldFaultBelowTheNewestSealDoesNotStopAnUpgrade() async throws {
        let f = try await Fixture(marked: false)
        var keys = f.keys
        try await f.database.write { [keys] db in
            for n in 0..<3 {
                try InstallLog.append(
                    kind: .loss, runId: nil, body: .object(["n": .number(Double(n))]), in: db)
            }
            _ = try Seals.sealInstall(keys: keys, ts: 1, in: db)
            try Fixture.dropTriggers(in: db)
            try db.execute(sql: "DELETE FROM install_log WHERE id = 3")
        }
        let marks = try await SealMarks.load(store: f.store, database: f.database)
        #expect(marks.book?.from == marks.book?.install)
        keys.marks = marks
        let run = try await f.run(events: 1)
        try await f.database.write { [keys] db in
            let seals = [
                try Seals.sealRun(run, keys: keys, ts: 2, in: db),
                try Seals.sealInstall(keys: keys, ts: 2, in: db),
            ]
            #expect(!seals.contains(nil))
        }
        await f.remove()
    }

    // Security negative: the mark is deleted. The log says that there was one, so there is no new
    // first mark. Bytes that are no marks are the same.
    @Test func aMarkThatWasTakenAwayIsNotTakenAgain() async throws {
        let f = try await Fixture()
        let run = try await f.run(events: 2)
        try await f.seal(run)
        for bytes in [nil, Data("no marks".utf8)] {
            f.store[f.marks.deviceId] = bytes
            let marks = try await SealMarks.load(store: f.store, database: f.database)
            #expect(marks.book == nil)
            var g = f
            g.keys.marks = marks
            let h = g
            try await h.add(run, 1)
            await #expect(performing: { try await h.seal(run) }, throws: Self.isRefusal)
            #expect(f.store[f.marks.deviceId] == bytes)
        }
        await f.remove()
    }

    // MARK: 4. The way out

    /// A folder with one ended and one live run, copied; then the log goes on and the copy is put
    /// back.
    private static func restored() async throws -> (Fixture, live: String) {
        let f = try await Fixture()
        try await f.end(f.run(events: 2))
        let live = try await f.run(events: 2)
        try await f.seal(live)
        await f.marks.settle()
        try await f.database.close()
        let copy = try makeTemporaryHome()
        try FileManager.default.removeItem(at: copy)
        try FileManager.default.copyItem(at: f.home, to: copy)
        let g = try await Fixture(home: f.home, store: f.store, keyStore: f.keyStore)
        try await g.add(live, 3)
        try await g.seal(live)
        try await g.end(g.run(events: 1))
        let h = try await g.restart(home: copy)
        try? FileManager.default.removeItem(at: f.home)
        return (h, live)
    }

    @Test func aRestoredLogIsNotSealedUntilAccepted() async throws {
        let (f, live) = try await Self.restored()
        try await f.add(live, 1)
        await #expect(performing: { try await f.seal(live) }, throws: Self.isRefusal)
        // The run ends meanwhile. Its records are kept, and its seal waits.
        let keys = f.keys
        try await f.database.write { db in
            try db.updateRunState(
                id: RunID(rawValue: live)!, to: .interrupted, startedAt: nil, endedAt: 500)
            try InstallLog.appendRunHead(
                runId: live, state: "interrupted", startedAt: nil, endedAt: 500, in: db)
            try f.database.lateSealer.waitForKeys(RunID(rawValue: live)!, in: db)
        }
        try await f.database.sealWaiting()
        await #expect(performing: { try await f.seal(live) }, throws: Self.isRefusal)
        try await f.accept()
        #expect(try await f.refusals().isEmpty)
        try await f.database.sealWaiting()
        let sealed = try await f.database.read { db in
            (try Seals.runHead(live, in: db), try Seals.lastSealed(runId: live, in: db))
        }
        #expect(sealed.0 == sealed.1)
        let result = try await Seals.resealAll(keys: keys, ts: 9, database: f.database)
        #expect(result.skipped.isEmpty && result.installSkipped == nil)
        let g = try await f.restart()
        #expect(try await g.refusals().isEmpty)
        await g.remove()
    }

    @Test func acceptingWritesTheOldMarkAndTheNewHead() async throws {
        let (f, live) = try await Self.restored()
        let old = try #require(f.marks.book)
        let shown = try await f.refusals()
        #expect(shown.map(\.runId) == [nil, live])
        try await f.accept(shown)
        let entries = try await f.database.read { try InstallLog.entries(in: $0) }
            .filter { $0.kind == .restoreAccepted }
        #expect(entries.map(\.runId) == [nil, live])
        for (entry, item) in zip(entries, shown) {
            guard case .object(let body) = try CanonicalJSON.parseStrict(entry.body) else { return }
            let mark = item.runId == nil ? old.install : old.runs[live]!
            #expect(body["markHead"] == .string(mark.head))
            #expect(body["markSeq"] == .number(Double(mark.seq)))
            #expect(body["newHead"] == .string(item.now.head))
            #expect(body["newSeq"] == .number(Double(item.now.seq)))
        }
        #expect(try await f.database.read { try InstallLog.verify(in: $0) } == nil)
        await f.remove()
    }

    // Security negative: whoever writes the disk can write the entry. It replaces no mark, and so
    // does a stop, or a refusal of the Keychain, between the entry and the mark.
    @Test func anAcceptEntryAloneReplacesNoMark() async throws {
        let (f, live) = try await Self.restored()
        try await f.add(live, 1)
        try await f.database.write { db in
            try InstallLog.append(
                kind: .restoreAccepted, runId: nil, body: .object(["newSeq": .number(1)]), in: db)
        }
        await #expect(performing: { try await f.seal(live) }, throws: Self.isRefusal)
        f.store.fail(SealMarkError.unavailable(-25308))
        await #expect(throws: SealMarkError.unavailable(-25308)) { try await f.accept() }
        f.store.fail(nil)
        await #expect(performing: { try await f.seal(live) }, throws: Self.isRefusal)
        let g = try await f.restart()
        #expect(try await !g.refusals().isEmpty)
        try await g.accept()
        #expect(try await g.refusals().isEmpty)
        await g.remove()
    }

    // Security negative: what is accepted is what the person was shown, and nothing else.
    @Test func onlyWhatWasShownIsAccepted() async throws {
        let (f, live) = try await Self.restored()
        let shown = try await f.refusals()
        await #expect(throws: SealMarkAcceptError.changedSinceShown) {
            try await f.accept([shown[0]])
        }
        try await f.rewrite(live)
        await #expect(throws: SealMarkAcceptError.changedSinceShown) { try await f.accept(shown) }
        #expect(try await !f.kinds().contains(.restoreAccepted))
        let g = try await Fixture()
        await #expect(throws: SealMarkAcceptError.nothingToAccept) { try await g.accept([]) }
        await g.remove()
        await f.remove()
    }

    @Test func aLostMarkIsAcceptedToo() async throws {
        let f = try await Fixture()
        try await f.seal(nil)
        f.store[f.marks.deviceId] = nil
        let g = try await f.restart()
        #expect(try await g.refusals().map(\.mark) == [nil])
        try await g.accept()
        let run = try await g.run(events: 1)
        #expect(try await g.seal(run) != nil)
        await g.remove()
    }

    // MARK: Migration 21

    @Test func migrationTwentyOneKeepsTheLogAndTakesTheNewKinds() async throws {
        let home = try makeTemporaryHome()
        let folder = try DataFolder.open(home: home)
        let old = try AviaryDatabase(folder: folder, migrations: Array(Migrations.all.prefix(20)))
        try await old.write { db in
            for n in 1...3 {
                try InstallLog.append(
                    kind: .loss, runId: nil, body: ["n": .number(Double(n))], ts: 10, in: db)
            }
        }
        let before = try await old.read { try InstallLog.entries(in: $0) }
        try await old.close()
        let new = try AviaryDatabase(folder: folder)
        #expect(try await new.read { try InstallLog.entries(in: $0) } == before)
        for kind in [InstallLogKind.markMade, .restoreAccepted] {
            try await new.write {
                _ = try InstallLog.append(kind: kind, runId: nil, body: [:], in: $0)
            }
        }
        #expect(try await new.read { try InstallLog.verify(in: $0) } == nil)
        try await new.close()
        try FileManager.default.removeItem(at: home)
    }
}
