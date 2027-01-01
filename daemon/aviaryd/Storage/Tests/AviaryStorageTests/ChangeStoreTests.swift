import AviaryKit
import AviaryTestSupport
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

@Suite struct ChangeStoreTests {
    private struct Fixture {
        let home: URL
        let database: AviaryDatabase
        let runId: RunID

        init() async throws {
            home = try makeTemporaryHome()
            database = try AviaryDatabase(folder: try DataFolder.open(home: home))
            let id = RunID(generator: ULIDGenerator())
            runId = id
            try await database.write { db in
                try db.insertRun(
                    Run(
                        id: id, projectId: "p-abc123", agentId: "claude-code", state: .completed,
                        cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                        guestUser: .agent, networkMode: .allowlist, changeApply: .manual))
            }
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        func changeSet(_ id: String = "cs1") -> ChangeSet {
            ChangeSet(id: id, runId: runId, checkpointN: 1, state: .pending, createdAt: 100)
        }

        func runStatus() async throws -> RunChangeStatus {
            let id = runId
            return try await database.read { db in
                try #require(try db.run(id: id)).changeStatus
            }
        }
    }

    /// The live change set keeps first-seen times, forgets files taken back, leaves the
    /// run's change status alone, and is refused for a run that is not running or has a final set.
    @Test func theLiveChangeSetKeepsFirstSeenAndLeavesTheRunStatusAlone() async throws {
        let f = try await Fixture()
        let run = f.runId
        // A run that is not running gets nothing.
        let refused = try await f.database.write { db in
            try db.replaceLiveChangeSet(
                runId: run, id: "live", rows: changes(["a"], set: "live"), turn: 1, at: 10)
        }
        #expect(refused == nil)
        try await f.database.write { db in
            try db.execute(sql: "UPDATE runs SET state = 'running'")
        }
        let first = try await f.database.write { db in
            try db.replaceLiveChangeSet(
                runId: run, id: "live", rows: changes(["a", "b"], set: "live"), turn: 1, at: 10)
        }
        #expect(first?.isLive == true)
        #expect(
            first?.stats?.firstSeen == [
                "a": ChangeFirstSeen(ts: 10, turn: 1),
                "b": ChangeFirstSeen(ts: 10, turn: 1),
            ])
        let second = try await f.database.write { db in
            try db.replaceLiveChangeSet(
                runId: run, id: "live", rows: changes(["b", "c"], set: "live"), turn: 2, at: 20)
        }
        #expect(
            second?.stats?.firstSeen == [
                "b": ChangeFirstSeen(ts: 10, turn: 1),
                "c": ChangeFirstSeen(ts: 20, turn: 2),
            ])
        #expect(try await f.runStatus() == RunChangeStatus.none)
        let counts = try await f.database.read { db in
            (try db.changeSets(runId: run).count, try db.changeCount(changesetId: "live"))
        }
        #expect(counts.0 == 1 && counts.1 == 2)
        // With a final set the run gets no live set.
        try await f.database.write { db in
            try db.insertChangeSet(f.changeSet("final"), changes: changes(["z"], set: "final"))
            try db.deleteLiveChangeSets(runId: run)
        }
        try await f.database.write { db in
            try db.execute(sql: "UPDATE runs SET state = 'running'")
        }
        let late = try await f.database.write { db in
            try db.replaceLiveChangeSet(
                runId: run, id: "live", rows: changes(["a"], set: "live"), turn: 3, at: 30)
        }
        #expect(late == nil)
        #expect(try await f.database.read { try $0.changeSets(runId: run).map(\.id) } == ["final"])
        await f.remove()
    }

    /// Each replace writes one host event in the same transaction, with the attrs the app reads.
    @Test func eachLiveReplaceWritesAHostEvent() async throws {
        let f = try await Fixture()
        let run = f.runId
        try await f.database.write { try $0.execute(sql: "UPDATE runs SET state = 'running'") }
        try await f.database.write { db in
            try db.replaceLiveChangeSet(
                runId: run, id: "live", rows: changes(["a", "b"], set: "live"), turn: 3, at: 10)
            try db.replaceLiveChangeSet(
                runId: run, id: "live", rows: changes(["a"], set: "live"), turn: nil, at: 20)
        }
        let events = try await f.database.read {
            try $0.eventsAfter(run: run, afterId: 0, limit: 10, kinds: [.checkpoint])
        }
        #expect(events.count == 2)
        #expect(events[0].source == .hostShare && events[0].trust == .host)
        #expect(events[0].summary == "Live changes: 2 files")
        #expect(
            events[0].attrs
                == .object([
                    "live": .string("true"), "files": .string("2"), "turn": .string("3"),
                    "changeSet": .string("live"),
                ]))
        #expect(
            events[1].attrs
                == .object([
                    "live": .string("true"), "files": .string("1"), "changeSet": .string("live"),
                ]))
        // A refused replace writes no event.
        try await f.database.write { try $0.execute(sql: "UPDATE runs SET state = 'completed'") }
        try await f.database.write { db in
            try db.replaceLiveChangeSet(
                runId: run, id: "live", rows: changes(["a"], set: "live"), turn: 4, at: 30)
        }
        let after = try await f.database.read {
            try $0.eventsAfter(run: run, afterId: 0, limit: 10, kinds: [.checkpoint]).count
        }
        #expect(after == 2)
        await f.remove()
    }

    /// Only live sets of runs that are not running go.
    @Test func staleLiveSetsOfRunsNotRunningAreRemoved() async throws {
        let f = try await Fixture()
        let run = f.runId
        try await f.database.write { try $0.execute(sql: "UPDATE runs SET state = 'running'") }
        try await f.database.write { db in
            try db.replaceLiveChangeSet(
                runId: run, id: "live", rows: changes(["a"], set: "live"), turn: 1, at: 10)
        }
        let kept = try await f.database.write { try $0.removeStaleLiveChangeSets(running: [run]) }
        #expect(kept == 0)
        #expect(try await f.database.read { try $0.changeSets(runId: run).count } == 1)
        let removed = try await f.database.write { try $0.removeStaleLiveChangeSets(running: []) }
        #expect(removed == 1)
        let left = try await f.database.read {
            (try $0.changeSets(runId: run).count, try $0.changeCount(changesetId: "live"))
        }
        #expect(left.0 == 0 && left.1 == 0)
        await f.remove()
    }

    private func changes(_ paths: [String], set: String = "cs1") -> [Change] {
        paths.map {
            Change(changesetId: set, path: $0, kind: .modified, baseHash: "b", agentHash: "a")
        }
    }

    @Test func checkpointInsertAndComplete() async throws {
        let f = try await Fixture()
        let run = f.runId
        try await f.database.write { db in
            try db.insertCheckpoint(
                Checkpoint(runId: run, n: 1, ts: 5, trigger: .runEnd, path: "runs/x/checkpoints/1"))
            #expect(try db.checkpoint(runId: run, n: 1)?.complete == false)
            try db.markCheckpointComplete(runId: run, n: 1)
            let stored = try #require(try db.checkpoint(runId: run, n: 1))
            #expect(
                stored.complete && stored.trigger == .runEnd
                    && stored.path == "runs/x/checkpoints/1")
            #expect(throws: AviaryError.self) { try db.markCheckpointComplete(runId: run, n: 2) }
        }
        await f.remove()
    }

    @Test func changeSetRoundTripAndRunStatus() async throws {
        let f = try await Fixture()
        var set = f.changeSet()
        set.incomplete = true
        set.stats = ChangeSetStats(added: 1, renamed: 1, addedLines: 4, flagged: 1)
        let stored = set
        let rows = [
            Change(
                changesetId: "cs1", path: "new", kind: .renamed, flags: [.large, .protected],
                oldPath: "old", reason: "r", baseHash: "b", agentHash: "a", mode: 0o755),
            Change(changesetId: "cs1", path: "plain", kind: .added, mode: 0o644, baseMode: 0o755),
        ]
        let run = f.runId
        try await f.database.write { db in
            let result = try db.insertChangeSet(stored, changes: rows)
            #expect(result.state == .pending && result.decidedAt == nil)
        }
        try await f.database.read { db in
            let back = try #require(try db.changeSet(id: "cs1"))
            #expect(back.incomplete && back.stats == stored.stats && back.state == .pending)
            #expect(try db.changeSets(runId: run).map(\.id) == ["cs1"])
            let page = try db.changes(changesetId: "cs1", limit: 10)
            #expect(page.map(\.path) == ["new", "plain"])
            #expect(page[0] == rows[0] && page[1] == rows[1])
            #expect(try db.changeCount(changesetId: "cs1") == 2)
        }
        #expect(try await f.runStatus() == .pending)
        await f.remove()
    }

    @Test func emptyChangeSetLeavesRunStatusNone() async throws {
        let f = try await Fixture()
        let set = f.changeSet()
        try await f.database.write { db in _ = try db.insertChangeSet(set, changes: []) }
        #expect(try await f.runStatus() == .none)
        await f.remove()
    }

    @Test func decisionsRecomputeStateDecidedAtAndRunStatus() async throws {
        let f = try await Fixture()
        let set = f.changeSet()
        let rows = changes(["a", "b", "c"])
        try await f.database.write { db in _ = try db.insertChangeSet(set, changes: rows) }

        let partial = try await f.database.write { db in
            try db.setDecisions(changesetId: "cs1", paths: ["a"], to: .applied, at: 200)
        }
        #expect(partial.state == .partial && partial.decidedAt == nil)
        #expect(try await f.runStatus() == .partial)

        let done = try await f.database.write { db in
            try db.setDecisions(changesetId: "cs1", paths: ["b", "c"], to: .skipped, at: 300)
        }
        #expect(done.state == .applied && done.decidedAt == 300)
        #expect(try await f.runStatus() == .applied)

        // Undo makes one row pending again: decidedAt clears.
        let undone = try await f.database.write { db in
            try db.setDecisions(changesetId: "cs1", paths: ["a"], to: .pending, at: 400)
        }
        #expect(undone.state == .pending && undone.decidedAt == nil)
        #expect(try await f.runStatus() == .pending)
        try await f.database.read { db in
            let stored = try #require(try db.changeSet(id: "cs1"))
            #expect(stored.state == .pending && stored.decidedAt == nil)
        }

        let discarded = try await f.database.write { db in
            try db.setDecisions(
                changesetId: "cs1", paths: ["a"], to: .discarded, at: 500)
        }
        #expect(discarded.state == .discarded && discarded.decidedAt == 500)
        #expect(try await f.runStatus() == .discarded)
        await f.remove()
    }

    @Test func unknownPathRollsBackEverything() async throws {
        let f = try await Fixture()
        let set = f.changeSet()
        let rows = changes(["a", "b"])
        try await f.database.write { db in _ = try db.insertChangeSet(set, changes: rows) }
        await #expect(throws: AviaryError.self) {
            try await f.database.write { db in
                try db.setDecisions(
                    changesetId: "cs1", paths: ["a", "missing"], to: .applied, at: 1)
            }
        }
        try await f.database.read { db in
            let rows = try db.changes(changesetId: "cs1", limit: 5)
            #expect(rows.allSatisfy { $0.decision == .pending })
        }
        await #expect(throws: AviaryError.self) {
            try await f.database.write { db in
                try db.setDecisions(changesetId: "nope", paths: [], to: .applied, at: 1)
            }
        }
        await f.remove()
    }

    @Test func missingRunIsRefused() async throws {
        let f = try await Fixture()
        let other = RunID(generator: ULIDGenerator())
        let set = ChangeSet(id: "x", runId: other, checkpointN: 1, state: .pending, createdAt: 1)
        await #expect(throws: AviaryError.self) {
            try await f.database.write { db in _ = try db.insertChangeSet(set, changes: []) }
        }
        try await f.database.read { db in
            let found = try db.changeSet(id: "x")
            #expect(found == nil)
        }
        await f.remove()
    }

    @Test func appliesLatestAndUndo() async throws {
        let f = try await Fixture()
        let run = f.runId
        let files = [
            ApplyFileEntry(path: "a", preHash: "1", postHash: "2", preMode: 0o644, postMode: 0o644)
        ]
        try await f.database.write { db in
            try db.insertApply(
                Apply(
                    id: "ap1", runId: run, changesetId: "cs1", mode: .manual, ts: 10, files: files))
            try db.insertApply(
                Apply(id: "ap2", runId: run, changesetId: "cs1", mode: .manual, ts: 20))
            #expect(try db.apply(id: "ap1")?.files == files)
            #expect(try db.latestApply(runId: run)?.id == "ap2")
            try db.setApplyUndone(id: "ap2", at: 30)
            #expect(try db.apply(id: "ap2")?.undoneAt == 30)
            #expect(try db.latestApply(runId: run)?.id == "ap1")
            #expect(throws: AviaryError.self) { try db.setApplyUndone(id: "ap2", at: 31) }
            #expect(throws: AviaryError.self) { try db.setApplyUndone(id: "none", at: 31) }
            try db.setApplyUndone(id: "ap1", at: 32)
            #expect(try db.latestApply(runId: run) == nil)
        }
        await f.remove()
    }

    @Test func twoHundredThousandRowsInsertAndPage() async throws {
        let f = try await Fixture()
        let set = f.changeSet()
        let rows = (0..<200_000).map {
            Change(
                changesetId: "cs1", path: String(format: "dir/file-%07d", $0), kind: .added,
                agentHash: "a")
        }
        let started = Date()
        try await f.database.write { db in _ = try db.insertChangeSet(set, changes: rows) }
        let pages = try await f.database.read { db -> (Int, String?) in
            var after: String?
            var total = 0
            var last: String?
            while true {
                let page = try db.changes(changesetId: "cs1", after: after, limit: 5000)
                if page.isEmpty { break }
                total += page.count
                last = page.last?.path
                after = last
            }
            return (total, last)
        }
        #expect(pages.0 == 200_000 && pages.1 == "dir/file-0199999")
        #expect(!checksTime || Date().timeIntervalSince(started) < 120)
        let all = try await f.database.write { db in
            try db.setDecisions(
                changesetId: "cs1", paths: ["dir/file-0000000"], to: .applied, at: 9)
        }
        #expect(all.state == .partial)
        await f.remove()
    }
}
