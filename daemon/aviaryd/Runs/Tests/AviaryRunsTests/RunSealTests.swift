import AviaryGateway
import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Testing

@testable import AviaryRuns

// A seal at each run end and with each heartbeat, over the
// run head and the installation head. The keys are in memory; no test touches the Keychain.

@Suite struct RunSealTests {
    private struct Fixture {
        let home: URL
        let database: AviaryDatabase
        let records: StoredRunRecords
        let keys: SealKeys
        let run: RunID

        init(heartbeat: Duration = .seconds(3600), unavailable: String? = nil) async throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-run-seals-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            database = try AviaryDatabase(folder: DataFolder.open(home: home))
            keys = try await SealKeys.prepare(store: InMemorySealKeyStore(), database: database)
            records = StoredRunRecords(
                database: database, now: { 5 }, heartbeatInterval: heartbeat,
                sealKeys: unavailable == nil ? keys : nil, sealUnavailable: unavailable)
            run = RunID(generator: ULIDGenerator())
            let row = Run(
                id: run, projectId: "p-abc123", agentId: "claude-code", state: .queued,
                cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
            try await database.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO projects (id, path, name, configValid, createdAt)
                        VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                        """)
                try db.insertRun(row)
            }
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        func running() async throws {
            try await records.move(run, to: .starting, startedAt: nil, endedAt: nil)
            try await records.move(run, to: .running, startedAt: 10, endedAt: nil)
        }

        func seals(run: Bool) async throws -> [StoredSeal] {
            let id = run ? self.run.rawValue : nil
            return try await database.read { try Seals.stored(runId: id, in: $0) }
        }
    }

    @Test func anEndedRunHasASealOverItsLastHash() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        let run = f.run.rawValue
        let last = try await f.database.read { db -> SealHead? in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: "SELECT id, hash FROM events WHERE runId = ? ORDER BY id DESC LIMIT 1",
                    arguments: [run])
            else { return nil }
            return SealHead(head: row["hash"], seq: row["id"])
        }
        let seals = try await f.seals(run: true)
        try #require(seals.count == 1)
        #expect(seals[0].head == last?.head)
        #expect(seals[0].seq == last?.seq)
        let body = try Seal.verify(seals[0].body, policy: .hybrid, keys: f.keys.verifyingKeys)
        #expect(body.runId == run && body.scope == .run)

        // The installation log is sealed too, over the run-head entry just written.
        let install = try await f.seals(run: false)
        let head = try await f.database.read { try Seals.installHead(in: $0) }
        #expect(install.last?.head == head?.head)
        _ = try Seal.verify(install[0].body, policy: .pq, keys: f.keys.verifyingKeys)
    }

    /// The event on a kept run that has ended is sealed too, so its log has no loose end.
    @Test func aRestartEventOfAnEndedRunIsSealed() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .interrupted, startedAt: nil, endedAt: 20)
        await f.records.recordRestart(f.run, "Continued in run x")
        let run = f.run.rawValue
        let last = try await f.database.read { db -> [String] in
            let row = try Row.fetchOne(
                db,
                sql: "SELECT hash, summary FROM events WHERE runId = ? ORDER BY id DESC LIMIT 1",
                arguments: [run])
            return [row?["hash"] ?? "", row?["summary"] ?? ""]
        }
        #expect(last[1] == "Continued in run x")
        let seals = try await f.seals(run: true)
        #expect(seals.count == 2 && seals.last?.head == last[0])
    }

    /// The faults the verifier finds in the run as it is stored now.
    private func faults(_ f: Fixture) async throws -> [LogFault] {
        let run = f.run.rawValue
        let records = try await f.database.read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM events WHERE runId = ? ORDER BY id", arguments: [run]
            ).map { LogVerifier.Record(event: try Event(row: $0), canonical: $0["canonical"]) }
        }
        let seals = try await f.seals(run: true).map(\.body)
        return LogVerifier.verify(
            LogVerifier.Input(
                runId: run, records: records, seals: seals, keys: f.keys.verifyingKeys)
        ).faults
    }

    /// The late loss: the gateway's sink writes a loss after the run's end marker and its
    /// last seal. An honest run must not read as one with an unsealed tail.
    @Test func aLossAfterTheEndIsSealed() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        #expect(try await faults(f).isEmpty)
        let sink = RecordSink(database: f.database, log: { _ in })
        sink.noteEventLoss(run: f.run, detail: "late")
        let run = f.run.rawValue
        var losses = 0
        for _ in 0..<600 where losses == 0 {
            await sink.flush()
            losses = try await f.database.read {
                try Int.fetchOne(
                    $0, sql: "SELECT COUNT(*) FROM events WHERE runId = ? AND kind = 'loss'",
                    arguments: [run]) ?? 0
            }
            if losses == 0 { try await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(losses == 1)
        #expect(try await faults(f).isEmpty)
    }

    /// The same for any other writer that comes after the end.
    @Test func aLateHostEventIsSealed() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        await f.records.recordHostEvent(f.run, .standby(byHand: false))
        #expect(try await faults(f).isEmpty)
        #expect(try await f.seals(run: true).count == 2)
    }

    private static func event(_ run: RunID, _ n: Int) -> Event {
        Event(
            runId: run, id: 0, ts: Int64(30 + n), kind: .net, source: .hostGateway, trust: .host,
            summary: "late \(n)", status: .ok)
    }

    /// Many late records of one write cost one seal of the run.
    @Test func manyLateRecordsOfOneWriteGetOneSeal() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        let run = f.run
        let install = try await f.seals(run: false).count
        try await f.database.write { db in
            for n in 0..<50 { try db.appendEvent(Self.event(run, n)) }
        }
        #expect(try await f.seals(run: true).count == 2)
        #expect(try await f.seals(run: false).count == install)
        #expect(try await faults(f).isEmpty)
    }

    /// A run that goes on is sealed by its heartbeats and its end, not by each write.
    @Test func aWriteToALiveRunIsNotSealed() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        let run = f.run
        try await f.database.write { _ = try $0.appendEvent(Self.event(run, 0)) }
        #expect(try await f.seals(run: true).isEmpty)
    }

    /// A write that fails after its record leaves neither the record nor a seal.
    @Test func aLateWriteThatFailsLeavesNeitherRecordNorSeal() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        let run = f.run
        await #expect(throws: AviaryError.self) {
            try await f.database.write { db in
                try db.appendEvent(Self.event(run, 0))
                throw AviaryError(.internal, message: "stopped here")
            }
        }
        // The next write to another table finds no note of the write that failed.
        try await f.database.write { try $0.execute(sql: "UPDATE runs SET vmId = 1") }
        #expect(try await f.seals(run: true).count == 1)
        #expect(try await faults(f).isEmpty)
    }

    /// Without a key the late record is kept, and the installation log says why no seal is there.
    @Test func aLateRecordIsKeptWhenNoSealCanBeMade() async throws {
        let f = try await Fixture(unavailable: "no key")
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        let run = f.run
        try await f.database.write { _ = try $0.appendEvent(Self.event(run, 0)) }
        let last = try await f.database.read {
            try String.fetchOne(
                $0, sql: "SELECT summary FROM events WHERE runId = ? ORDER BY id DESC LIMIT 1",
                arguments: [run.rawValue])
        }
        #expect(last == "late 0")
        #expect(try await f.seals(run: true).isEmpty)
        let notes = try await f.database.read { try InstallLog.entries(in: $0) }.filter {
            $0.kind == .sealUnavailable
        }
        #expect(notes.count == 1)
    }

    /// The file history writes through a function of its own; it comes to the same step.
    @Test func aLateEventOfTheFileHistoryIsSealed() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        let store = FileVersionStore(
            database: f.database, blobs: BlobStore(folder: try DataFolder.open(home: f.home)))
        try await store.stop(runId: f.run, ts: 30, reason: "late")
        #expect(try await f.seals(run: true).count == 2)
        #expect(try await faults(f).isEmpty)
    }

    /// Someone with the disk and no keys: the same file, opened by a program that seals nothing.
    private func addForeign(_ f: Fixture, _ n: Int = 90) async throws {
        let other = try AviaryDatabase(folder: DataFolder.open(home: f.home))
        let run = f.run
        try await other.write { _ = try $0.appendEvent(Self.event(run, n)) }
        try await other.close()
    }

    /// A late write must not sign a record that somebody else put after the last
    /// seal, by whichever way it comes.
    @Test func aLateWriteDoesNotSealAForeignTail() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        let sealed = try #require(try await f.seals(run: true).last)
        try await addForeign(f)
        let run = f.run
        let before = LogFault(kind: .unsealedTail, seq: sealed.seq + 1, detail: "")
        #expect(try await faults(f).map(\.kind) == [before.kind])
        try await f.database.write { _ = try $0.appendEvent(Self.event(run, 1)) }
        await f.records.recordRestart(run, "Continued in run x")
        await f.records.recordHostEvent(run, .standby(byHand: false))
        #expect(try await f.seals(run: true).count == 1)
        let after = try await faults(f)
        #expect(after.map(\.kind) == [.unsealedTail] && after.first?.seq == before.seq)
        // The records are there all the same.
        let count = try await f.database.read {
            try Int.fetchOne(
                $0, sql: "SELECT COUNT(*) FROM events WHERE runId = ?", arguments: [run.rawValue])
        }
        #expect(count == Int(sealed.seq) + 4)
    }

    /// A row in `seals` that is no valid seal does not stand for one, and a changed record under
    /// the seal is not signed over.
    @Test func aLateWriteTrustsNoFalseSealAndNoChangedRecord() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        let run = f.run
        try await addForeign(f)
        try await f.database.write { db in
            let head = try #require(try Seals.runHead(run.rawValue, in: db))
            let real = try #require(try Seals.stored(runId: run.rawValue, in: db).last)
            try db.execute(
                sql: """
                    INSERT INTO seals (scope, runId, head, seq, ts, body)
                    VALUES ('run', ?, ?, ?, 21, ?)
                    """, arguments: [run.rawValue, head.head, head.seq, real.body])
        }
        try await f.database.write { _ = try $0.appendEvent(Self.event(run, 1)) }
        #expect(try await f.seals(run: true).count == 2)

        let g = try await Fixture()
        defer { Task { await g.remove() } }
        try await g.running()
        try await g.records.move(g.run, to: .completed, startedAt: nil, endedAt: 20)
        let second = g.run
        try await g.database.write { db in
            for name in try String.fetchAll(
                db, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger'")
            {
                try db.execute(sql: "DROP TRIGGER \"\(name)\"")
            }
            try db.execute(
                sql: """
                    UPDATE events SET canonical = CAST(REPLACE(CAST(canonical AS TEXT),
                        '"completed"', '"failed"') AS BLOB) WHERE runId = ?
                    """, arguments: [second.rawValue])
        }
        try await g.database.write { _ = try $0.appendEvent(Self.event(second, 1)) }
        #expect(try await g.seals(run: true).count == 1)
        #expect(try await faults(g).map(\.kind).contains(.unsealedTail))
    }

    /// Late writes one after another: each finds the seal of the one before directly below it.
    @Test func lateWritesOneAfterAnotherAreEachSealed() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        let run = f.run
        for n in 0..<4 {
            try await f.database.write { db in
                try db.appendEvent(Self.event(run, n))
                // A part that is rolled back does not move the first record of the write.
                try db.inSavepoint {
                    try db.appendEvent(Self.event(run, 50))
                    return .rollback
                }
                try db.appendEvent(Self.event(run, 60 + n))
            }
            #expect(try await faults(f).isEmpty)
        }
        await f.records.recordRestart(run, "Continued in run x")
        #expect(try await f.seals(run: true).count == 6)
        #expect(try await faults(f).isEmpty)
    }

    /// A run whose end could not be sealed (no key), after the daemon started again with its keys: a
    /// late write leaves it as it is, and a reseal is what it needs. After that late writes are
    /// sealed again.
    @Test func aRunLeftUnsealedNeedsAReseal() async throws {
        let f = try await Fixture(unavailable: "no key")
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        let run = f.run
        try await f.database.write { _ = try $0.appendEvent(Self.event(run, 0)) }
        let next = StoredRunRecords(database: f.database, now: { 6 }, sealKeys: f.keys)
        await next.recordRestart(run, "Continued in run x")
        #expect(try await f.seals(run: true).isEmpty)
        let keys = f.keys
        let result = try await f.database.write { try Seals.resealAll(keys: keys, ts: 40, in: $0) }
        #expect(result.skipped.isEmpty)
        try await f.database.write { _ = try $0.appendEvent(Self.event(run, 1)) }
        #expect(try await f.seals(run: true).count == 2)
        // The note in the run stays: it was live without a key.
        #expect(try await faults(f).map(\.kind) == [.sealUnavailable])
    }

    /// Late records written before the Keychain answered are sealed when it does, but
    /// not when somebody else wrote after them, or before them.
    @Test(arguments: ["none", "between", "after"])
    func lateRecordsWaitForTheKeys(foreign: String) async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        let run = f.run
        // The daemon starts again; its keys are not there yet.
        let holder = SealKeyHolder()
        let next = StoredRunRecords(database: f.database, now: { 6 }, sealKeyHolder: holder)
        await next.recordRestart(run, "Continued in run x")
        if foreign == "between" { try await addForeign(f) }
        try await f.database.write { _ = try $0.appendEvent(Self.event(run, 1)) }
        if foreign == "after" { try await addForeign(f) }
        #expect(try await f.seals(run: true).count == 1)
        let reasons = try await f.database.read { try InstallLog.entries(in: $0) }.filter {
            $0.kind == .sealUnavailable
        }.map { String(decoding: $0.body, as: UTF8.self) }
        #expect(reasons.count == 1 && reasons[0].contains("a record came after the end"))
        try await f.database.sealWaiting()
        #expect(try await f.seals(run: true).count == 1)
        holder.set(.ready(f.keys))
        try await f.database.sealWaiting()
        #expect(try await f.seals(run: true).count == (foreign == "none" ? 2 : 1))
        #expect(try await faults(f).isEmpty == (foreign == "none"))
    }

    /// Without the keys nothing is noted over a tail of somebody else: the reason would take the
    /// place of `unsealed-tail`.
    @Test func aForeignTailGetsNoExcuse() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        try await addForeign(f)
        let next = StoredRunRecords(database: f.database, now: { 6 }, sealUnavailable: "no key")
        await next.recordRestart(f.run, "Continued in run x")
        let entries = try await f.database.read { try InstallLog.entries(in: $0) }
        #expect(!entries.contains { $0.kind == .sealUnavailable })
    }

    @Test func aLiveRunGetsASealPerHeartbeat() async throws {
        let f = try await Fixture(heartbeat: .milliseconds(20))
        defer { Task { await f.remove() } }
        try await f.running()
        var seals: [StoredSeal] = []
        for _ in 0..<400 where seals.count < 2 {
            try await Task.sleep(for: .milliseconds(25))
            seals = try await f.seals(run: true)
        }
        try #require(seals.count >= 2)
        // Each seal names the head at its time: the heartbeat written in the same transaction.
        #expect(seals[0].head != seals[1].head)
        #expect(seals[1].seq > seals[0].seq)
        for seal in seals {
            _ = try Seal.verify(seal.body, policy: .hybrid, keys: f.keys.verifyingKeys)
        }
        // Heartbeats do not move the install head, so it is sealed once,
        // not once per heartbeat.
        let install = try await f.seals(run: false)
        #expect(install.count == 1)
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        // The end writes a `run-head` entry, which moves the install head: a new install seal.
        #expect(try await f.seals(run: false).count == 2)
    }

    // Negative: with no keys the run is never silently unsealed. A live run gets one
    // `seal unavailable` system event with the reason, and the install log one entry.
    @Test func missingKeysAreSaidInTheRunAndTheInstallLog() async throws {
        let f = try await Fixture(heartbeat: .milliseconds(20), unavailable: "Keychain locked")
        defer { Task { await f.remove() } }
        try await f.running()
        try await Task.sleep(for: .milliseconds(120))
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        let run = f.run.rawValue
        let summaries = try await f.database.read { db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT summary FROM events WHERE runId = ? AND kind = 'system'
                    AND json_extract(attrs, '$.reason') = 'Keychain locked'
                    """, arguments: [run])
        }
        #expect(summaries == ["Seal unavailable: Keychain locked"])
        let entries = try await f.database.read { try InstallLog.entries(in: $0) }
        #expect(entries.filter { $0.kind == .sealUnavailable }.count == 1)
        #expect(try await f.seals(run: true).isEmpty)
        #expect(try await f.database.read { try InstallLog.verify(in: $0) } == nil)
    }
}
