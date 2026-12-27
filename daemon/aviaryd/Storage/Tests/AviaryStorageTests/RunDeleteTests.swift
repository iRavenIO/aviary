import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// Delete an ended run with all of its data. Every test works in a fresh temporary
/// home folder; nothing reaches the real data folder.
@Suite struct RunDeleteTests {
    private struct Fixture {
        let home: URL
        let folder: DataFolder
        let database: AviaryDatabase
        let blobs: BlobStore
        let deleter: RunDelete

        init() throws {
            home = try makeTemporaryHome()
            folder = try DataFolder.open(home: home)
            database = try AviaryDatabase(folder: folder)
            blobs = BlobStore(folder: folder)
            deleter = RunDelete(database: database, store: blobs, data: folder)
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        func insert(_ state: RunState) async throws -> RunID {
            let id = RunID(generator: ULIDGenerator())
            let run = Run(
                id: id, projectId: "p-abc123", agentId: "claude-code", state: state,
                cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
            try await database.write { try $0.insertRun(run) }
            return id
        }

        /// One row in every table that holds a run's data, a run folder with files, and two
        /// blobs: one only this run uses and one shared with `sharedWith`.
        func seed(_ id: RunID, sharedWith: RunID? = nil, readOnly: Bool = false) async throws -> (
            own: String, shared: String
        ) {
            let refs = BlobRefs(database: database, store: blobs)
            let own = try await refs.store(Data("own \(id.rawValue)".utf8), for: id)
            let shared = try await refs.store(Data("shared".utf8), for: id)
            if let other = sharedWith { try await refs.add(shared, for: other) }
            let run = id.rawValue
            let changeSet = "cs-\(run)"
            try await database.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO events (runId, id, ts, kind, source, trust, summary, status)
                        VALUES (?, 1, 1, 'system', 'host.vm', 'host', 's', 'ok');
                        """, arguments: [run])
                try db.execute(
                    sql:
                        "INSERT INTO events_fts (runId, eventId, summary, content) VALUES (?, 1, 'a', 'b')",
                    arguments: [run])
                try db.execute(
                    sql: """
                        INSERT INTO connections (runId, id, startTs, protocol, visibility, status)
                        VALUES (?, 1, 1, 'tcp', 'host', 'open');
                        """, arguments: [run])
                try db.execute(
                    sql: """
                        INSERT INTO exchanges (runId, id, connectionId, ts, method, host, path)
                        VALUES (?, 1, 1, 1, 'GET', 'h', '/');
                        """, arguments: [run])
                try db.execute(
                    sql: "INSERT INTO drop_counters (runId, kind, packets) VALUES (?, 'k', 1)",
                    arguments: [run])
                try db.execute(
                    sql: "INSERT INTO logs (runId, seq, ts, line) VALUES (?, 1, 1, 'l')",
                    arguments: [run])
                try db.execute(
                    sql: "INSERT INTO checkpoints (runId, n, ts, trigger) VALUES (?, 1, 1, 'stop')",
                    arguments: [run]
                )
                try db.execute(
                    sql: """
                        INSERT INTO changesets (id, runId, checkpointN, state, createdAt)
                        VALUES (?, ?, 1, 'pending', 1);
                        """, arguments: [changeSet, run])
                try db.execute(
                    sql: "INSERT INTO changes (changesetId, path, kind) VALUES (?, 'a', 'added')",
                    arguments: [changeSet])
                try db.execute(
                    sql: """
                        INSERT INTO applies (id, runId, changesetId, mode, ts)
                        VALUES (?, ?, ?, 'manual', 1);
                        """, arguments: ["ap-\(run)", run, changeSet])
                try db.execute(
                    sql: "INSERT INTO direct_changes (runId, path, kind) VALUES (?, 'a', 'added')",
                    arguments: [run])
                try db.execute(
                    sql: """
                        INSERT INTO file_versions (runId, path, seq, ts, op, hash, size, stored)
                        VALUES (?, 'a', 1, 1, 'create', ?, 3, 1);
                        """, arguments: [run, own])
                // A stopped VM whose folder went at its stop.
                try db.execute(
                    sql: """
                        INSERT INTO vms (id, kind, guest, profile, state, runId, createdAt)
                        VALUES (?, 'run', 'linux', 'default', 'stopped', ?, 1);
                        """, arguments: ["vm-\(run)", run])
            }
            let dir = self.folder.runFolder(id).appendingPathComponent("workspace/deep/er")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: dir.appendingPathComponent("f.txt"))
            // A read-only folder must not stop the removal.
            if readOnly { chmod(dir.path, 0o500) }
            return (own, shared)
        }

        /// The count of rows that belong to `id` over every table.
        func rows(_ id: RunID) async throws -> Int {
            let run = id.rawValue
            return try await database.read { db in
                var total = 0
                // every table with a `runId` column, read from the schema, so a
                // table the delete forgets is counted too.
                let tables = try String.fetchAll(
                    db,
                    sql: """
                        SELECT m.name FROM sqlite_master m
                        WHERE m.type = 'table' AND m.name NOT LIKE 'events_fts_%'
                          AND EXISTS (SELECT 1 FROM pragma_table_info(m.name) WHERE name = 'runId')
                        """)
                #expect(tables.contains("vms") && tables.contains("events_fts"))
                for table in tables {
                    total +=
                        try Int.fetchOne(
                            db, sql: "SELECT COUNT(*) FROM \(table) WHERE runId = ?",
                            arguments: [run]) ?? 0
                }
                total +=
                    try Int.fetchOne(
                        db,
                        sql:
                            "SELECT COUNT(*) FROM changes WHERE changesetId = ?",
                        arguments: ["cs-\(run)"]) ?? 0
                total +=
                    try Int.fetchOne(
                        db, sql: "SELECT COUNT(*) FROM runs WHERE id = ?", arguments: [run]) ?? 0
                return total
            }
        }

        func exists(_ url: URL) -> Bool {
            var info = stat()
            return lstat(url.path, &info) == 0
        }
    }

    private func code(_ error: Error) -> AviaryError.Code? { (error as? AviaryError)?.code }

    @Test func deletesEveryRowTheBlobsAndTheFolderOfTheRunOnly() async throws {
        let f = try Fixture()
        let target = try await f.insert(.completed)
        let other = try await f.insert(.failed)
        let targetBlobs = try await f.seed(target, sharedWith: other, readOnly: true)
        let otherBlobs = try await f.seed(other)
        let before = try await f.rows(other)
        #expect(try await f.rows(target) > 10)

        let outcome = try await f.deleter.delete(target, authorisedBy: DeleteRunRequest.adminRight)

        #expect(try await f.rows(target) == 0)
        #expect(!f.exists(f.folder.runFolder(target)))
        #expect(!(try f.blobs.contains(hash: targetBlobs.own)))
        #expect(try f.blobs.contains(hash: targetBlobs.shared))
        #expect(outcome.folderRemoved)
        #expect(outcome.blobsDeleted == 1)
        // The other run keeps all of its data.
        #expect(try await f.rows(other) == before)
        #expect(f.exists(f.folder.runFolder(other)))
        #expect(try f.blobs.contains(hash: otherBlobs.own))
        await f.remove()
    }

    /// A VM row kept for the VM sweep (its folder waits for `deleteAfter`) stays, so
    /// the sweep still removes that folder; a stopped VM without one goes with the run.
    @Test func aVMRowThatWaitsForTheSweepIsKept() async throws {
        let f = try Fixture()
        let id = try await f.insert(.completed)
        try await f.database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO vms (id, kind, guest, profile, state, runId, createdAt, deleteAfter)
                    VALUES ('vm-kept', 'run', 'linux', 'default', 'stopped', ?, 1, 99);
                    INSERT INTO vms (id, kind, guest, profile, state, runId, createdAt)
                    VALUES ('vm-gone', 'run', 'linux', 'default', 'stopped', ?, 1);
                    """, arguments: [id.rawValue, id.rawValue])
        }
        try await f.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)
        let left = try await f.database.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM vms ORDER BY id")
        }
        #expect(left == ["vm-kept"])
        await f.remove()
    }

    /// Security negative test: a blob file that can't be removed after the commit
    /// does not stop the removal of the run folder, and the caller hears of it.
    @Test func aBlobThatCannotBeRemovedStillLetsTheFolderGo() async throws {
        let f = try Fixture()
        let id = try await f.insert(.completed)
        let blobs = try await f.seed(id)
        let blob = try f.blobs.path(forHash: blobs.own).path
        #expect(chflags(blob, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(blob, 0) }
        do {
            try await f.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)
            Issue.record("the failure was not reported")
        } catch {
            #expect(code(error) == .internal)
        }
        #expect(try await f.rows(id) == 0)
        #expect(!f.exists(f.folder.runFolder(id)))
        chflags(blob, 0)
        await f.remove()
    }

    /// Security negative test: a run folder that could not be removed after the
    /// commit keeps its delete mark and is removed by the sweep at the next start.
    @Test func aMarkedFolderLeftByAFailedDeleteIsSweptAtTheNextStart() async throws {
        let f = try Fixture()
        let id = try await f.insert(.completed)
        _ = try await f.seed(id)
        let marked = f.folder.runs.appendingPathComponent(RunDelete.trashName(id))
        let stuck = f.folder.runFolder(id).appendingPathComponent("workspace/stuck").path
        let stuckMarked = marked.appendingPathComponent("workspace/stuck").path
        #expect(FileManager.default.createFile(atPath: stuck, contents: Data("s".utf8)))
        #expect(chflags(stuck, UInt32(UF_IMMUTABLE)) == 0)
        defer {
            chflags(stuck, 0)
            chflags(stuckMarked, 0)
        }
        do {
            try await f.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)
            Issue.record("the failure was not reported")
        } catch {
            #expect(code(error) == .internal)
        }
        #expect(try await f.rows(id) == 0)
        #expect(!f.exists(f.folder.runFolder(id)))
        #expect(f.exists(marked))
        // A second delete finds no row.
        await #expect(throws: AviaryError.self) {
            try await f.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)
        }
        chflags(stuckMarked, 0)
        #expect(try await f.deleter.sweepDeletedFolders() == [id.rawValue])
        #expect(!f.exists(marked))
        await f.remove()
    }

    /// The folder's removal is handed over: the delete answers, and a removal that never ran,
    /// as when the service stops, is done by the sweep at the next start.
    @Test func aRemovalHandedOverIsFinishedByTheSweep() async throws {
        let f = try Fixture()
        let id = try await f.insert(.completed)
        _ = try await f.seed(id)
        let marked = f.folder.runs.appendingPathComponent(RunDelete.trashName(id))
        let later = RunDelete(
            database: f.database, store: f.blobs, data: f.folder, removeLater: { _ in })
        try await later.delete(id, authorisedBy: DeleteRunRequest.adminRight)
        #expect(try await f.rows(id) == 0)
        #expect(!f.exists(f.folder.runFolder(id)))
        #expect(f.exists(marked))
        #expect(try await f.deleter.sweepDeletedFolders() == [id.rawValue])
        #expect(!f.exists(marked))
        await f.remove()
    }

    /// A delete between its mark and its commit while the start's sweep removes: the sweep
    /// works from the marks it read before, so it neither removes nor renames that folder.
    @Test func theRemovalTouchesOnlyWhatWasCollected() async throws {
        let f = try Fixture()
        let old = try await f.insert(.completed)
        _ = try await f.seed(old)
        let later = RunDelete(
            database: f.database, store: f.blobs, data: f.folder, removeLater: { _ in })
        try await later.delete(old, authorisedBy: DeleteRunRequest.adminRight)
        let collected = try await f.deleter.collectDeletedFolders()
        #expect(collected == [old.rawValue])

        let running = try await f.insert(.completed)
        _ = try await f.seed(running)
        let marked = f.folder.runs.appendingPathComponent(RunDelete.trashName(running))
        try FileManager.default.moveItem(at: f.folder.runFolder(running), to: marked)
        #expect(f.deleter.removeDeletedFolders(collected) == [old.rawValue])
        #expect(f.exists(marked))
        #expect(!f.exists(f.folder.runFolder(running)))
        await f.remove()
    }

    /// Security negative test (coordinator): the sweep never removes a folder only because
    /// its row is missing, as after a lost or restored database. Unmarked folders stay.
    @Test func anUnmarkedFolderWithoutARowSurvivesTheSweep() async throws {
        let f = try Fixture()
        let orphan = RunID(generator: ULIDGenerator())
        let folder = f.folder.runFolder(orphan).appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("f.txt"))
        let odd = f.folder.runs.appendingPathComponent(".deleting-not-a-run", isDirectory: true)
        try FileManager.default.createDirectory(at: odd, withIntermediateDirectories: true)
        let lower = f.folder.runs.appendingPathComponent(
            ".deleting-" + RunID(generator: ULIDGenerator()).rawValue.lowercased(),
            isDirectory: true)
        try FileManager.default.createDirectory(at: lower, withIntermediateDirectories: true)
        #expect(try await f.deleter.sweepDeletedFolders().isEmpty)
        #expect(f.exists(folder.appendingPathComponent("f.txt")))
        #expect(f.exists(odd))
        #expect(f.exists(lower))
        await f.remove()
    }

    /// Security negative test (coordinator): a link planted under a marked name is removed
    /// as a link; the folder it points at is not entered.
    @Test func aLinkPlantedAsAMarkedEntryIsUnlinkedNotFollowed() async throws {
        let f = try Fixture()
        try FileManager.default.createDirectory(
            at: f.folder.runs, withIntermediateDirectories: true)
        let outside = f.home.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let precious = outside.appendingPathComponent("precious.txt")
        try Data("keep".utf8).write(to: precious)
        let id = RunID(generator: ULIDGenerator())
        let link = f.folder.runs.appendingPathComponent(RunDelete.trashName(id))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        #expect(try await f.deleter.sweepDeletedFolders() == [id.rawValue])
        #expect(!f.exists(link))
        #expect(FileManager.default.fileExists(atPath: precious.path))
        await f.remove()
    }

    /// A marked folder whose run still has a row (a stop between the mark and the commit) gets
    /// its own name back and keeps its data.
    @Test func aMarkedFolderWhoseRunStillHasARowIsRestored() async throws {
        let f = try Fixture()
        let id = try await f.insert(.completed)
        _ = try await f.seed(id)
        let marked = f.folder.runs.appendingPathComponent(RunDelete.trashName(id))
        try FileManager.default.moveItem(at: f.folder.runFolder(id), to: marked)
        #expect(try await f.deleter.sweepDeletedFolders().isEmpty)
        #expect(!f.exists(marked))
        #expect(f.exists(f.folder.runFolder(id).appendingPathComponent("workspace/deep/er/f.txt")))
        await f.remove()
    }

    @Test func refusesARunThatHasNotEndedAndDeletesNothing() async throws {
        let f = try Fixture()
        for state in [RunState.queued, .starting, .running, .paused] {
            let id = try await f.insert(state)
            _ = try await f.seed(id)
            let before = try await f.rows(id)
            do {
                try await f.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)
                Issue.record("a \(state) run must not be deleted")
            } catch {
                #expect(code(error) == .invalidState, "\(state)")
            }
            #expect(try await f.rows(id) == before, "\(state)")
            #expect(f.exists(f.folder.runFolder(id)), "\(state)")
        }
        await f.remove()
    }

    @Test func anUnknownRunAndASecondDeleteAreNotFound() async throws {
        let f = try Fixture()
        let unknown = RunID(generator: ULIDGenerator())
        do {
            try await f.deleter.delete(unknown, authorisedBy: DeleteRunRequest.adminRight)
            Issue.record("an unknown run must be refused")
        } catch { #expect(code(error) == .notFound) }
        let id = try await f.insert(.interrupted)
        _ = try await f.seed(id)
        try await f.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)
        do {
            try await f.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)
            Issue.record("a second delete must be refused")
        } catch { #expect(code(error) == .notFound) }
        await f.remove()
    }

    /// Security negative test: an id that only matches a real run when case is ignored names
    /// the same folder on the Mac, and it is refused before anything is touched.
    @Test func aLowerCaseFormOfARealIdIsRefused() async throws {
        let f = try Fixture()
        let id = try await f.insert(.completed)
        _ = try await f.seed(id)
        let lower = RunID(rawValue: id.rawValue.lowercased())
        if let lower {
            do {
                try await f.deleter.delete(lower, authorisedBy: DeleteRunRequest.adminRight)
                Issue.record("a lower-case id must be refused")
            } catch { #expect(code(error) == .notFound) }
        }
        #expect(try await f.rows(id) > 0)
        #expect(f.exists(f.folder.runFolder(id)))
        await f.remove()
    }

    /// Security negative test: a link inside the run folder is unlinked, never followed, so the
    /// folder and the file it points at outside the data folder stay.
    @Test func aLinkInTheRunFolderIsNotFollowed() async throws {
        let f = try Fixture()
        let id = try await f.insert(.completed)
        _ = try await f.seed(id)
        let outside = f.home.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let precious = outside.appendingPathComponent("precious.txt")
        try Data("keep".utf8).write(to: precious)
        let run = f.folder.runFolder(id)
        try FileManager.default.createSymbolicLink(
            at: run.appendingPathComponent("workspace/link"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(
            at: run.appendingPathComponent("filelink"), withDestinationURL: precious)

        try await f.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)

        #expect(!f.exists(run))
        #expect((try? Data(contentsOf: precious)) == Data("keep".utf8))
        await f.remove()
    }

    /// Security negative test: when the run folder itself is a link, only the link goes.
    @Test func aRunFolderThatIsALinkRemovesOnlyTheLink() async throws {
        let f = try Fixture()
        let id = try await f.insert(.completed)
        let outside = f.home.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let precious = outside.appendingPathComponent("precious.txt")
        try Data("keep".utf8).write(to: precious)
        try FileManager.default.createSymbolicLink(
            at: f.folder.runFolder(id), withDestinationURL: outside)

        try await f.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)

        #expect(!f.exists(f.folder.runFolder(id)))
        #expect((try? Data(contentsOf: precious)) == Data("keep".utf8))
        await f.remove()
    }

    /// Security negative test: when `runs/` is a link out of the data folder, nothing is
    /// deleted, not even a row.
    @Test func aRunsFolderThatIsALinkIsRefusedBeforeAnyRowGoes() async throws {
        let f = try Fixture()
        let id = try await f.insert(.completed)
        _ = try await f.seed(id)
        let outside = f.home.appendingPathComponent("moved-runs", isDirectory: true)
        try FileManager.default.moveItem(at: f.folder.runs, to: outside)
        try FileManager.default.createSymbolicLink(at: f.folder.runs, withDestinationURL: outside)
        let before = try await f.rows(id)
        do {
            try await f.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)
            Issue.record("a linked runs folder must be refused")
        } catch { #expect(code(error) == .internal) }
        #expect(try await f.rows(id) == before)
        #expect(f.exists(outside.appendingPathComponent(id.rawValue)))
        await f.remove()
    }

    private func tombstones(_ f: Fixture) async throws -> [InstallLogEntry] {
        try await f.database.read { db in
            try InstallLog.entries(in: db).filter { $0.kind == .tombstone }
        }
    }

    /// The delete leaves one tombstone in the install log with the run id, the
    /// event count and the right, and the chain still verifies.
    @Test func anAcceptedDeleteLeavesATombstoneThatChains() async throws {
        let f = try Fixture()
        let id = try await f.insert(.completed)
        _ = try await f.seed(id)
        try await f.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight, at: 1234)

        #expect(try await f.rows(id) == 0)
        let stones = try await tombstones(f)
        #expect(stones.count == 1)
        let stone = try #require(stones.first)
        #expect(stone.runId == id.rawValue)
        #expect(stone.ts == 1234)
        let body = try JSONSerialization.jsonObject(with: stone.body) as? [String: Any]
        #expect(body?["runId"] as? String == id.rawValue)
        #expect(body?["eventCount"] as? Int == 1)
        #expect(body?["authorisedBy"] as? String == "system.privilege.admin")
        #expect(body?["kind"] as? String == "tombstone")
        #expect(try await f.database.read { try InstallLog.verify(in: $0) } == nil)
        await f.remove()
    }

    /// Security negative test: a failure after the tombstone (the delete of the run's row is
    /// made to fail) rolls back the tombstone and every row: one transaction.
    @Test func aFailureAfterTheTombstoneRollsBothBack() async throws {
        let f = try Fixture()
        let id = try await f.insert(.completed)
        _ = try await f.seed(id)
        let before = try await f.rows(id)
        try await f.database.write { db in
            try db.execute(
                sql: """
                    CREATE TEMP TRIGGER refuse_run_delete BEFORE DELETE ON runs
                    BEGIN SELECT RAISE(ABORT, 'refused'); END
                    """)
        }
        await #expect(throws: (any Error).self) {
            try await f.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)
        }
        #expect(try await f.rows(id) == before)
        #expect(try await tombstones(f).isEmpty)
        #expect(f.exists(f.folder.runFolder(id)))
        await f.remove()
    }

    /// Security negative test: a refused delete (a live run, an unknown run) writes no
    /// tombstone.
    @Test func aRefusedDeleteWritesNoTombstone() async throws {
        let f = try Fixture()
        let live = try await f.insert(.running)
        await #expect(throws: AviaryError.self) {
            try await f.deleter.delete(live, authorisedBy: DeleteRunRequest.adminRight)
        }
        await #expect(throws: AviaryError.self) {
            try await f.deleter.delete(
                RunID(generator: ULIDGenerator()), authorisedBy: DeleteRunRequest.adminRight)
        }
        #expect(try await tombstones(f).isEmpty)
        await f.remove()
    }
}
