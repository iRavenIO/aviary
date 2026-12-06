import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryChanges

// Amendment C68: an apply of the live change set at a turn end, while the run goes on. Every
// folder is in a temporary home. The turn signals are given to the gate by hand.

@Suite(.serialized) struct LiveApplyTests {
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
        await f.service.setLiveGap(.zero)
        return head
    }

    /// Turn `turn` runs, ends, and its listing is made.
    private func endTurn(_ f: ServiceFixture, _ turn: Int) async {
        f.service.applyGate.turnBegan(run: f.run)
        f.service.applyGate.turnEnded(run: f.run)
        f.service.applyGate.turnNumbered(run: f.run, turn: turn)
        #expect(await f.service.refreshLive(run: f.run, turn: turn) == nil)
    }

    private func liveSummary(_ f: ServiceFixture) async throws -> ChangeSetSummary {
        try #require(try await f.service.changeSets(run: f.run).first { $0.changeSet.isLive })
    }

    private func paths(_ f: ServiceFixture) async throws -> [String] {
        let id = try await liveSummary(f).changeSet.id
        return try await f.service.changeSet(
            ChangeSetRequest(runId: f.run.rawValue, changeSetId: id)
        ).rows.map(\.change.path)
    }

    private func request(
        _ f: ServiceFixture, _ id: String, _ paths: [String], turn: Int?,
        resolutions: [String: ChangeResolution] = [:]
    ) -> ApplyChangesRequest {
        ApplyChangesRequest(
            runId: f.run.rawValue, changeSetId: id, selections: paths, resolutions: resolutions,
            liveTurn: turn)
    }

    private func text(_ folder: String, _ path: String) -> String? {
        FileManager.default.contents(atPath: folder + "/" + path).map {
            String(decoding: $0, as: UTF8.self)
        }
    }

    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func anApplyAtATurnEndWritesTheSourceMovesTheBaseAndUndoRestoresBoth() async throws {
        let f = try await ServiceFixture(helper: true)
        let head = try await live(f)
        for side in [f.baseline, f.project, head] { f.put("a.txt", "base\n", in: side) }
        f.put("a.txt", "agent\n", in: head)
        f.put("new.txt", "new\n", in: head)
        await endTurn(f, 1)
        let summary = try await liveSummary(f)
        #expect(summary.applicableLive == true && summary.liveTurn == 1)

        let result = try await f.service.apply(
            request(f, summary.changeSet.id, ["a.txt", "new.txt"], turn: 1))
        #expect(result.status == .applied)
        #expect(f.read("a.txt") == "agent\n" && f.read("new.txt") == "new\n")
        // The base holds the applied state, so the next turn's listing does not show the files.
        #expect(text(f.baseline, "a.txt") == "agent\n" && text(f.baseline, "new.txt") == "new\n")
        #expect(!f.service.applyGate.isApplying(run: f.run))
        f.put("later.txt", "x\n", in: head)
        await endTurn(f, 2)
        #expect(try await paths(f) == ["later.txt"])

        // Undo restores the project exactly, and the base, so the files are offered again.
        let undo = try await f.service.undo(
            ApplyRef(runId: f.run.rawValue, applyId: result.applyId))
        #expect(undo.status == .undone)
        #expect(f.read("a.txt") == "base\n" && f.read("new.txt") == nil)
        #expect(text(f.baseline, "a.txt") == "base\n" && text(f.baseline, "new.txt") == nil)
        await endTurn(f, 3)
        #expect(try await paths(f) == ["a.txt", "later.txt", "new.txt"])
    }

    /// Security negative tests: the daemon refuses an apply while a turn runs, without the
    /// turn, for an older turn, and before any turn end it heard of.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func anApplyDuringATurnOrOfAnOlderTurnIsRefusedAndWritesNothing() async throws {
        let f = try await ServiceFixture(helper: true)
        let head = try await live(f)
        f.put("a.txt", "agent\n", in: head)
        // No turn end heard (a restart, say): not applicable.
        #expect(await f.service.refreshLive(run: f.run, turn: 1) == nil)
        let id = try await liveSummary(f).changeSet.id
        #expect(try await liveSummary(f).applicableLive == false)
        await expectAviary(.invalidState) {
            try await f.service.apply(request(f, id, ["a.txt"], turn: 1))
        }
        await endTurn(f, 1)
        // The next turn began: the agent is working.
        f.service.applyGate.turnBegan(run: f.run)
        #expect(try await liveSummary(f).applicableLive == false)
        await expectAviary(.invalidState) {
            try await f.service.apply(request(f, id, ["a.txt"], turn: 1))
        }
        // Turn 2 ended but the request names turn 1, or no turn.
        f.service.applyGate.turnEnded(run: f.run)
        f.service.applyGate.turnNumbered(run: f.run, turn: 2)
        _ = await f.service.refreshLive(run: f.run, turn: 2)
        for turn in [1, nil] as [Int?] {
            await expectAviary(.invalidState) {
                try await f.service.apply(request(f, id, ["a.txt"], turn: turn))
            }
        }
        // A turn number that comes after the next turn began never marks it ended.
        f.service.applyGate.turnBegan(run: f.run)
        f.service.applyGate.turnNumbered(run: f.run, turn: 2)
        await expectAviary(.invalidState) {
            try await f.service.apply(request(f, id, ["a.txt"], turn: 2))
        }
        #expect(f.read("a.txt") == nil)
        #expect(try await f.decision(id, "a.txt") == .pending)
        // Discard stays refused during the run.
        await expectAviary(.invalidState) {
            try await f.service.discard(ChangeSetRef(runId: f.run.rawValue, changeSetId: id))
        }
    }

    /// Security negative test: a file the agent changed after the turn end is not written.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func aFileTheAgentChangedAfterTheListingIsRefused() async throws {
        let f = try await ServiceFixture(helper: true)
        let head = try await live(f)
        f.put("a.txt", "reviewed\n", in: head)
        await endTurn(f, 1)
        let id = try await liveSummary(f).changeSet.id
        f.put("a.txt", "not reviewed\n", in: head)
        await expectAviary(.invalidState) {
            try await f.service.apply(request(f, id, ["a.txt"], turn: 1))
        }
        #expect(f.read("a.txt") == nil && text(f.baseline, "a.txt") == nil)
        #expect(!f.service.applyGate.isApplying(run: f.run))
    }

    /// Security negative test: never two writers. A second apply while the first holds the
    /// gate is refused; terminal input waits for the first and goes on once it ends.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func aSecondApplyIsRefusedAndATurnStartWaitsForTheApply() async throws {
        let gate = StepGate()
        let held = Mutex(false)
        let faults = ApplyFaults(stop: { step in
            guard step == .beforeJournal else { return false }
            let first = held.withLock { was -> Bool in
                defer { was = true }
                return !was
            }
            if first {
                gate.hold()
            }
            return false
        })
        let f = try await ServiceFixture(faults: faults, helper: true)
        let head = try await live(f)
        f.put("a.txt", "one\n", in: head)
        f.put("b.txt", "two\n", in: head)
        await endTurn(f, 1)
        let id = try await liveSummary(f).changeSet.id
        let first = Task { try await f.service.apply(request(f, id, ["a.txt"], turn: 1)) }
        await gate.waitEntered()
        #expect(f.service.applyGate.isApplying(run: f.run))
        await expectAviary(.invalidState) {
            try await f.service.apply(request(f, id, ["b.txt"], turn: 1))
        }
        let started = Mutex(false)
        let input = Task {
            await f.service.applyGate.waitForTurnStart(run: f.run)
            started.withLock { $0 = true }
        }
        // A bound in steps, not in time: the input task must reach the gate.
        var steps = 0
        while f.service.applyGate.waitingCount(run: f.run) == 0, steps < 1_000_000 {
            await Task.yield()
            steps += 1
        }
        #expect(f.service.applyGate.waitingCount(run: f.run) == 1)
        #expect(!started.withLock { $0 })
        gate.open()
        #expect(try await first.value.status == .applied)
        await input.value
        #expect(started.withLock { $0 })
        #expect(f.read("a.txt") == "one\n" && f.read("b.txt") == nil)
    }

    /// Security negative test: an apply that fails releases the hold; nothing stays stuck.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func aFailedApplyReleasesTheHold() async throws {
        let faults = ApplyFaults(stop: { $0 == .beforeJournal })
        let f = try await ServiceFixture(faults: faults, helper: true)
        let head = try await live(f)
        f.put("a.txt", "x\n", in: head)
        await endTurn(f, 1)
        let id = try await liveSummary(f).changeSet.id
        do {
            _ = try await f.service.apply(request(f, id, ["a.txt"], turn: 1))
            Issue.record("the stopped apply returned")
        } catch {}
        #expect(!f.service.applyGate.isApplying(run: f.run))
        await f.service.applyGate.waitForTurnStart(run: f.run)
        #expect(f.read("a.txt") == nil)
    }

    /// Security negative test: a file changed on the Mac since the base goes through the
    /// conflict rules; Keep mine keeps it.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func aHostChangeSinceTheBaseIsAConflictAndIsNotOverwritten() async throws {
        let f = try await ServiceFixture(helper: true)
        let head = try await live(f)
        f.put("a.txt", "base\n", in: f.baseline)
        f.put("a.txt", "mine\n", in: f.project)
        f.put("a.txt", "agent\n", in: head)
        await endTurn(f, 1)
        let id = try await liveSummary(f).changeSet.id
        let unresolved = try? await f.service.apply(request(f, id, ["a.txt"], turn: 1))
        #expect(unresolved?.status != .applied || f.read("a.txt") == "mine\n")
        #expect(f.read("a.txt") == "mine\n")
        let kept = try await f.service.apply(
            request(f, id, ["a.txt"], turn: 1, resolutions: ["a.txt": .keepMine]))
        #expect(kept.status == .applied)
        #expect(f.read("a.txt") == "mine\n")
    }

    /// Security negative tests: the path checks hold through the live entry. A row that
    /// climbs out with `..` and a link out of the workspace are refused.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func pathsOutOfTheProjectAreRefusedThroughTheLiveEntry() async throws {
        let f = try await ServiceFixture(helper: true)
        let head = try await live(f)
        let outside = f.root + "/outside"
        f.put("secret.txt", "secret\n", in: outside)
        try FileManager.default.createSymbolicLink(
            atPath: head + "/link", withDestinationPath: outside)
        await endTurn(f, 1)
        let id = try await liveSummary(f).changeSet.id
        let listed = try await paths(f)
        if listed.contains("link") {
            await expectAviary(.invalidState) {
                try await f.service.apply(request(f, id, ["link"], turn: 1))
            }
        }
        // A row the listing would never make, put in by hand.
        let escape = Change(
            changesetId: id, path: "../escape.txt", kind: .added,
            agentHash: ApplyFixture.hash("secret\n"), mode: 0o644)
        let inside = Change(
            changesetId: id, path: "link/secret.txt", kind: .added,
            agentHash: ApplyFixture.hash("secret\n"), mode: 0o644)
        try await f.database.write { db in
            try escape.insert(db)
            try inside.insert(db)
        }
        for path in ["../escape.txt", "link/secret.txt"] {
            await expectAviary(.invalidState) {
                try await f.service.apply(request(f, id, [path], turn: 1))
            }
        }
        #expect(!FileManager.default.fileExists(atPath: f.root + "/escape.txt"))
        #expect(f.read("link") == nil && f.read("link/secret.txt") == nil)
        #expect(text(f.baseline, "link/secret.txt") == nil)
    }

    /// A crash between the write and the base move leaves the old base. The next listing shows
    /// the file again, and its apply finds the project equal to the agent's copy: no conflict,
    /// nothing overwritten.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func aBaseLeftBehindByACrashIsRecoveredByTheNextApply() async throws {
        let f = try await ServiceFixture(helper: true)
        let head = try await live(f)
        for side in [f.baseline, f.project] { f.put("a.txt", "base\n", in: side) }
        f.put("a.txt", "agent\n", in: head)
        await endTurn(f, 1)
        let id = try await liveSummary(f).changeSet.id
        #expect(try await f.service.apply(request(f, id, ["a.txt"], turn: 1)).status == .applied)
        // The state a crash before the base move leaves.
        f.put("a.txt", "base\n", in: f.baseline)
        await endTurn(f, 2)
        #expect(try await paths(f) == ["a.txt"])
        let again = try await f.service.apply(request(f, id, ["a.txt"], turn: 2))
        #expect(again.status == .applied)
        #expect(f.read("a.txt") == "agent\n" && text(f.baseline, "a.txt") == "agent\n")
        await endTurn(f, 3)
        #expect(try await paths(f).isEmpty)
    }

    // MARK: Review points

    /// Security negative test (review point 1): a Finish of an interrupted live apply is
    /// refused while a turn runs and writes nothing; at a turn end it goes through the gate,
    /// moves the base and marks no row of the newer listing.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func aFinishOfALiveApplyWaitsForATurnEndAndMovesTheBase() async throws {
        let stop = Mutex(true)
        let faults = ApplyFaults(stop: { step in
            step == .beforeOperation(0) && stop.withLock { $0 }
        })
        let f = try await ServiceFixture(faults: faults, helper: true)
        let head = try await live(f)
        for side in [f.baseline, f.project] { f.put("a.txt", "base\n", in: side) }
        f.put("a.txt", "agent\n", in: head)
        await endTurn(f, 1)
        let id = try await liveSummary(f).changeSet.id
        await expectAviary(.internal) {
            try await f.service.apply(request(f, id, ["a.txt"], turn: 1))
        }
        stop.withLock { $0 = false }
        #expect(!f.service.applyGate.isApplying(run: f.run))
        let applyId = try #require(await f.service.interruptedApplies(f.run).first?.applyId)
        let finish = ResumeApplyRequest(runId: f.run.rawValue, applyId: applyId, choice: .finish)

        f.service.applyGate.turnBegan(run: f.run)
        await expectAviary(.invalidState) { try await f.service.resumeApply(finish) }
        #expect(f.read("a.txt") == "base\n")

        // The turn ends with a newer listing of the same id that still lists a.txt.
        f.service.applyGate.turnEnded(run: f.run)
        f.service.applyGate.turnNumbered(run: f.run, turn: 2)
        _ = await f.service.refreshLive(run: f.run, turn: 2)
        let done = try await f.service.resumeApply(finish)
        #expect(done.status == .applied)
        #expect(f.read("a.txt") == "agent\n" && text(f.baseline, "a.txt") == "agent\n")
        #expect(!f.service.applyGate.isApplying(run: f.run))
        let decision = try await f.database.read { db in
            try String.fetchOne(
                db, sql: "SELECT decision FROM changes WHERE changesetId = ? AND path = ?",
                arguments: [id, "a.txt"])
        }
        #expect(decision == nil || decision == ChangeDecision.pending.rawValue)
        await endTurn(f, 3)
        #expect(try await paths(f).isEmpty)
    }

    /// Security negative test (review point 2): an Undo of a live apply once the run has ended
    /// is refused, and the project keeps the agent's work.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func anUndoOfALiveApplyAfterTheRunEndedIsRefused() async throws {
        let f = try await ServiceFixture(helper: true)
        let head = try await live(f)
        for side in [f.baseline, f.project] { f.put("a.txt", "base\n", in: side) }
        f.put("a.txt", "agent\n", in: head)
        await endTurn(f, 1)
        let id = try await liveSummary(f).changeSet.id
        let result = try await f.service.apply(request(f, id, ["a.txt"], turn: 1))
        #expect(result.status == .applied)
        let run = f.run
        try await f.database.write { db in
            try db.execute(
                sql: "UPDATE runs SET state = 'completed' WHERE id = ?", arguments: [run.rawValue])
        }
        do {
            _ = try await f.service.undo(ApplyRef(runId: run.rawValue, applyId: result.applyId))
            Issue.record("the Undo was not refused")
        } catch let error as AviaryError {
            #expect(error.code == .invalidState)
            #expect(error.message.contains("the run has ended since"))
        }
        #expect(f.read("a.txt") == "agent\n" && text(f.baseline, "a.txt") == "agent\n")
    }

    /// Security negative test (review point 3): an Undo of a live apply is refused while a
    /// listing of the live set is under way, and changes nothing.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func anUndoOfALiveApplyIsRefusedDuringAListing() async throws {
        let f = try await ServiceFixture(helper: true)
        let head = try await live(f)
        for side in [f.baseline, f.project] { f.put("a.txt", "base\n", in: side) }
        f.put("a.txt", "agent\n", in: head)
        await endTurn(f, 1)
        let id = try await liveSummary(f).changeSet.id
        let result = try await f.service.apply(request(f, id, ["a.txt"], turn: 1))
        await f.service.setLiveBusy(f.run, true)
        await expectAviary(.invalidState) {
            try await f.service.undo(ApplyRef(runId: f.run.rawValue, applyId: result.applyId))
        }
        #expect(f.read("a.txt") == "agent\n" && text(f.baseline, "a.txt") == "agent\n")
        await f.service.setLiveBusy(f.run, false)
        let undo = try await f.service.undo(
            ApplyRef(runId: f.run.rawValue, applyId: result.applyId))
        #expect(undo.status == .undone && f.read("a.txt") == "base\n")
    }

    /// Review point 5: an apply that waits for a clean-up of the root does not hold the turn gate,
    /// so the agent's input goes on meanwhile.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func anApplyThatWaitsForTheRootDoesNotHoldTheInput() async throws {
        let f = try await ServiceFixture(helper: true)
        let head = try await live(f)
        for side in [f.baseline, f.project] { f.put("a.txt", "base\n", in: side) }
        f.put("a.txt", "agent\n", in: head)
        await endTurn(f, 1)
        let id = try await liveSummary(f).changeSet.id
        let (_, project) = try await f.service.loadRun(f.run)
        let key = ChangeService.rootKey(project, run: f.run)
        try await f.service.holdAsCleanup(key)
        let service = f.service
        let applying = Task { try await service.apply(request(f, id, ["a.txt"], turn: 1)) }
        for _ in 0..<10_000 { await Task.yield() }
        let held = f.service.applyGate.isApplying(run: f.run)
        #expect(!held)
        // Input goes on while the apply waits; without the fix it would wait for the root too.
        if !held { await f.service.applyGate.waitForTurnStart(run: f.run) }
        await f.service.releaseCleanup(key)
        #expect(try await applying.value.status == .applied)
    }

    /// Review point 6: a turn end the gate hears after it forgot the run does not make the run
    /// known, and so never idle, again.
    @Test func aTurnEndAfterForgetDoesNotMakeTheRunIdle() {
        let gate = LiveApplyGate()
        let run = RunID(generator: ULIDGenerator())
        gate.turnBegan(run: run)
        gate.forget(run: run)
        gate.turnEnded(run: run)
        gate.turnNumbered(run: run, turn: 1)
        #expect(!gate.isIdle(run: run, turn: 1))
        #expect(throws: AviaryError.self) { try gate.claim(run: run, turn: 1) }
    }
}
