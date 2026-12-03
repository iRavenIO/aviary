import AviaryKit
import AviaryStorage
import CryptoKit
import Darwin
import Foundation
import GRDB
import Testing

@testable import AviaryChanges

// The live change set of a running run (M5 wave 5). Everything is in a temporary home. The
// project folder gets a `.git` folder and is hashed before and after: it must not change.

@Suite(.serialized) struct LiveChangesTests {
    private let vm: VMID = "vm-001"

    /// The run is `running`, has a VM, and the VM's share workspace exists.
    private func live(_ f: ServiceFixture) async throws -> String {
        let vm = vm
        let run = f.run
        try await f.database.write { db in
            try db.execute(
                sql: "UPDATE runs SET state = 'running', vmId = ? WHERE id = ?",
                arguments: [vm.rawValue, run.rawValue])
        }
        let head = try f.data.shareWorkspace(vm).path
        try FileManager.default.createDirectory(atPath: head, withIntermediateDirectories: true)
        return head
    }

    /// The names, sizes, modes and content hashes of every entry under `folder`.
    private func fingerprint(_ folder: String) -> [String] {
        var lines: [String] = []
        let walker = FileManager.default.enumerator(atPath: folder)
        while let name = walker?.nextObject() as? String {
            let full = folder + "/" + name
            var info = stat()
            guard lstat(full, &info) == 0 else { continue }
            var line = "\(name) \(info.st_mode) \(info.st_size)"
            if (info.st_mode & S_IFMT) == S_IFREG,
                let data = FileManager.default.contents(atPath: full)
            {
                line += " " + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
            lines.append(line)
        }
        return lines.sorted()
    }

    private func page(_ f: ServiceFixture, _ id: String) async throws -> ChangeSetPage {
        try await f.service.changeSet(ChangeSetRequest(runId: f.run.rawValue, changeSetId: id))
    }

    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func aTurnsChangesCarryTheirFirstSeenTimeAndTurnAndTheProjectIsUntouched() async throws {
        let f = try await ServiceFixture(helper: true)
        await f.service.setLiveGap(.zero)
        let head = try await live(f)
        f.put("kept.txt", "same\n", in: f.baseline)
        f.put("kept.txt", "same\n", in: head)
        // A project folder with a repository inside, as a user's would be.
        try FileManager.default.createDirectory(
            atPath: f.project + "/.git/refs/heads", withIntermediateDirectories: true)
        f.put(".git/HEAD", "ref: refs/heads/main\n", in: f.project)
        f.put("src/code.swift", "let x = 1\n", in: f.project)
        let before = fingerprint(f.project)

        // Turn 1: the agent adds a README.
        f.put("README.md", "hello\n", in: head)
        #expect(await f.service.refreshLive(run: f.run, turn: 1) == nil)
        let first = try await f.service.changeSets(run: f.run)
        #expect(first.count == 1 && first[0].changeSet.isLive && first[0].total == 1)
        let one = try await page(f, first[0].changeSet.id)
        #expect(one.rows.map(\.change.path) == ["README.md"])
        #expect(one.rows[0].firstSeenTurn == 1)
        // The summary does not carry the map; the rows do (review M2).
        #expect(one.summary.changeSet.stats?.firstSeen == nil)
        #expect(first[0].changeSet.stats?.firstSeen == nil)
        let seenAt = try #require(one.rows[0].firstSeenAt)

        // Turn 2: a second file, and the README changes again; it keeps its first time.
        f.put("README.md", "hello again\n", in: head)
        f.put("lib/util.swift", "x\n", in: head)
        try await Task.sleep(for: .milliseconds(20))
        #expect(await f.service.refreshLive(run: f.run, turn: 2) == nil)
        let second = try await f.service.changeSets(run: f.run)
        #expect(second.count == 1)
        let two = try await page(f, second[0].changeSet.id)
        #expect(two.rows.map(\.change.path) == ["README.md", "lib/util.swift"])
        #expect(two.rows[0].firstSeenTurn == 1 && two.rows[0].firstSeenAt == seenAt)
        #expect(two.rows[1].firstSeenTurn == 2)
        #expect(try #require(two.rows[1].firstSeenAt) > seenAt)

        // A file the agent took back is forgotten.
        try FileManager.default.removeItem(atPath: head + "/lib/util.swift")
        _ = await f.service.refreshLive(run: f.run, turn: 3)
        let third = try await page(f, try await f.service.changeSets(run: f.run)[0].changeSet.id)
        #expect(third.rows.map(\.change.path) == ["README.md"])

        // The run's status chip is not touched, and the project folder is byte-identical.
        let status = try await f.database.read { try $0.run(id: f.run)?.changeStatus }
        #expect(status == RunChangeStatus.none)
        #expect(fingerprint(f.project) == before)
        #expect(f.read("README.md") == nil)
    }

    /// Security negative tests: the live set can be neither applied nor discarded, and other
    /// states of the run make no live set.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func theLiveSetCannotBeAppliedOrDiscardedAndOnlyARunningRunGetsOne() async throws {
        let f = try await ServiceFixture(helper: true)
        let head = try await live(f)
        f.put("a.txt", "x\n", in: head)
        _ = await f.service.refreshLive(run: f.run, turn: 1)
        let id = try await f.service.changeSets(run: f.run)[0].changeSet.id
        let before = fingerprint(f.project)
        await expectAviary(.invalidState) {
            try await f.service.apply(
                ApplyChangesRequest(runId: f.run.rawValue, changeSetId: id, selections: ["a.txt"]))
        }
        await expectAviary(.invalidState) {
            try await f.service.discard(ChangeSetRef(runId: f.run.rawValue, changeSetId: id))
        }
        #expect(fingerprint(f.project) == before)
        #expect(try await f.decision(id, "a.txt") == .pending)

        // A run that ended, one with no VM, and an unknown run get nothing.
        let ended = try await ServiceFixture(helper: true)
        ended.put("b.txt", "x\n", in: try ended.data.shareWorkspace("vm-002").path)
        #expect(await ended.service.refreshLive(run: ended.run, turn: 1) == nil)
        #expect(try await ended.service.changeSets(run: ended.run).isEmpty)
        let stranger = RunID(generator: ULIDGenerator())
        #expect(await f.service.refreshLive(run: stranger, turn: 1) == nil)
        let noHelper = try await ServiceFixture()
        _ = try await noHelper.database.write { db in
            try db.execute(sql: "UPDATE runs SET state = 'running'")
        }
        #expect(await noHelper.service.refreshLive(run: noHelper.run, turn: 1) == nil)
    }

    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func theLiveDiffOfOneFileReadsTheWorkspaceAndNotTheCheckpoint() async throws {
        let f = try await ServiceFixture(helper: true)
        let head = try await live(f)
        f.put("a.txt", "one\n", in: f.baseline)
        f.put("a.txt", "two\n", in: head)
        _ = await f.service.refreshLive(run: f.run, turn: 1)
        let diff = try await f.service.fileDiff(
            FileDiffRequest(runId: f.run.rawValue, path: "a.txt", checkpoint: 0))
        let lines = diff.hunks.flatMap(\.lines)
        #expect(lines.contains(DiffLine(op: .added, text: "two\n")))
        // The final checkpoint has no such row yet.
        await expectAviary(.notFound) {
            try await f.service.fileDiff(FileDiffRequest(runId: f.run.rawValue, path: "a.txt"))
        }
    }

    /// The final change set takes the live set's first-seen times and replaces it.
    @Test func theFinalSetTakesTheFirstSeenTimesAndTheLiveSetGoes() async throws {
        let f = try await ServiceFixture()
        let run = f.run
        try await f.database.write { db in
            try db.execute(sql: "UPDATE runs SET state = 'running'")
            let rows = ["a.txt", "gone.txt"].map {
                Change(changesetId: "", path: $0, kind: .added, mode: 0o644)
            }
            try db.replaceLiveChangeSet(runId: run, id: "live-x", rows: rows, turn: 2, at: 77)
            try db.execute(sql: "UPDATE runs SET state = 'completed'")
        }
        let final = try await f.changeSet([Change(changesetId: "", path: "a.txt", kind: .added)])
        try await f.database.write { try $0.carryLiveFirstSeen(runId: run, into: final) }
        let sets = try await f.service.changeSets(run: run)
        #expect(sets.count == 1 && !sets[0].changeSet.isLive)
        let one = try await page(f, final)
        #expect(one.rows[0].firstSeenAt == 77 && one.rows[0].firstSeenTurn == 2)
        #expect(one.summary.changeSet.stats?.firstSeen == nil)
        let stored = try await f.database.read { try $0.changeSet(id: final)?.stats?.firstSeen }
        #expect(stored?.keys.sorted() == ["a.txt"])
    }

    // MARK: Review fixes (D7)

    /// M1, L1: turn ends that come within the gap make one trailing refresh with the newest
    /// turn, not one diff each.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func aBurstOfTurnEndsCostsOneImmediateAndOneTrailingRefresh() async throws {
        let f = try await ServiceFixture(helper: true)
        let head = try await live(f)
        await f.service.setLiveGap(.milliseconds(600))
        f.put("a.txt", "a\n", in: head)
        #expect(await f.service.refreshLive(run: f.run, turn: 1) == nil)
        f.put("b.txt", "b\n", in: head)
        // These come too soon: nothing is diffed now.
        #expect(await f.service.refreshLive(run: f.run, turn: 2) == nil)
        #expect(await f.service.refreshLive(run: f.run, turn: 3) == nil)
        let now = try await page(f, try await f.service.changeSets(run: f.run)[0].changeSet.id)
        #expect(now.rows.map(\.change.path) == ["a.txt"])
        // The trailing refresh comes after the gap, once, with the newest turn.
        var later: ChangeSetPage?
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(50))
            let sets = try await f.service.changeSets(run: f.run)
            if sets.first?.total == 2 {
                later = try await page(f, sets[0].changeSet.id)
                break
            }
        }
        let trailing = try #require(later)
        #expect(trailing.rows.map(\.change.path) == ["a.txt", "b.txt"])
        #expect(trailing.rows[0].firstSeenTurn == 1 && trailing.rows[1].firstSeenTurn == 3)
        // Nothing more is scheduled.
        f.put("c.txt", "c\n", in: head)
        try await Task.sleep(for: .milliseconds(900))
        #expect(try await f.service.changeSets(run: f.run)[0].total == 2)
    }

    /// M3: the live workspace is read only for a running run.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func theLiveDiffIsRefusedWhenTheRunIsNotRunning() async throws {
        let f = try await ServiceFixture(helper: true)
        let head = try await live(f)
        f.put("a.txt", "x\n", in: head)
        _ = await f.service.refreshLive(run: f.run, turn: 1)
        let run = f.run
        try await f.database.write { db in
            try db.execute(
                sql: "UPDATE runs SET state = 'completed' WHERE id = ?", arguments: [run.rawValue])
        }
        await expectAviary(.invalidState) {
            try await f.service.fileDiff(
                FileDiffRequest(runId: run.rawValue, path: "a.txt", checkpoint: 0))
        }
    }

    /// L2: a link in place of the share workspace is not read.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func aLinkInPlaceOfTheShareWorkspaceGivesNoLiveSet() async throws {
        let f = try await ServiceFixture(helper: true)
        let head = try await live(f)
        let elsewhere = f.root + "/elsewhere"
        try FileManager.default.createDirectory(
            atPath: elsewhere, withIntermediateDirectories: true)
        f.put("secret.txt", "x\n", in: elsewhere)
        try FileManager.default.removeItem(atPath: head)
        try FileManager.default.createSymbolicLink(atPath: head, withDestinationPath: elsewhere)
        #expect(await f.service.refreshLive(run: f.run, turn: 1) == nil)
        #expect(try await f.service.changeSets(run: f.run).isEmpty)
    }

    private func seedLive(_ world: CheckpointWorld) async throws {
        let run = world.run
        try await world.database.write { db in
            try db.replaceLiveChangeSet(
                runId: run, id: "live-x",
                rows: [Change(changesetId: "", path: "a.txt", kind: .added, mode: 0o644)],
                turn: 1, at: 5)
        }
    }

    /// M3: the live set goes when the final one cannot be made, and on recovery.
    @Test func theLiveSetGoesWhenNoCheckpointWasMadeWhenTheDiffFailsAndOnRecovery() async throws {
        // No checkpoint at all.
        let none = try await CheckpointWorld()
        try await seedLive(none)
        let noneCheckpoints = try none.checkpoints()
        _ = await noneCheckpoints.makeChangeSet(run: none.run)
        #expect(try await none.changeSets().isEmpty)

        // The final diff fails.
        let failing = try await CheckpointWorld()
        let broken = try failing.checkpoints(helper: try failing.fakeHelper("echo bad >&2; exit 1"))
        _ = await failing.capture(broken)
        try await seedLive(failing)
        let notes = await broken.makeChangeSet(run: failing.run)
        #expect(notes.first?.contains("could not be listed") == true)
        #expect(try await failing.changeSets().isEmpty)

        // A restart finds a run with a live set and no checkpoint.
        let restarted = try await CheckpointWorld()
        try await seedLive(restarted)
        _ = await (try restarted.checkpoints()).recover(run: restarted.run)
        #expect(try await restarted.changeSets().allSatisfy { !$0.isLive })
    }
}
