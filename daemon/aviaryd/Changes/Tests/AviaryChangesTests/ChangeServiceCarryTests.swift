import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Foundation
import Testing

@testable import AviaryChanges

/// Migration 11: the undecided change set of a resumed run is carried into the new run, and
/// can no longer be applied, discarded or undone where it was.
@Suite struct ChangeServiceCarryTests {
    func status(_ f: ServiceFixture, _ run: RunID) async throws -> RunChangeStatus? {
        try await f.database.read { try $0.run(id: run)?.changeStatus }
    }

    /// A set with `a` applied and `b` pending, carried into a second run.
    func carried(_ f: ServiceFixture) async throws -> (set: String, into: RunID, apply: String) {
        let set = try await f.changeSet([f.modified("a"), f.added("b")])
        let applied = try await f.service.apply(
            ApplyChangesRequest(runId: f.run.rawValue, changeSetId: set, selections: ["a"]))
        #expect(try await status(f, f.run) == .partial)
        let into = try await f.otherRun()
        let carry = try await f.service.carry(source: f.run, into: into)
        #expect(carry == WorkspaceCarry(source: f.run, baseFromHead: ["a"]))
        return (set, into, applied.applyId)
    }

    @Test func aCarriedSetIsMarkedAndShownAsCarried() async throws {
        let f = try await ServiceFixture()
        let (set, into, _) = try await carried(f)
        #expect(try await status(f, f.run) == .carried)
        let page = try await f.service.changeSet(
            ChangeSetRequest(runId: f.run.rawValue, changeSetId: set))
        #expect(page.summary.carriedInto == into.rawValue)
        #expect(page.summary.undoableApplyId == nil)
        #expect(try await f.service.changeSets(run: f.run).map(\.carriedInto) == [into.rawValue])
        // The rows are kept as they were.
        #expect(try await f.decision(set, "a") == .applied)
        #expect(try await f.decision(set, "b") == .pending)
    }

    /// Security: a carried set is never written into the project a second time.
    @Test func applyDiscardAndUndoOfACarriedSetAreRefused() async throws {
        let f = try await ServiceFixture()
        let (set, _, applyId) = try await carried(f)
        await expectAviary(.invalidState) {
            try await f.service.apply(
                ApplyChangesRequest(runId: f.run.rawValue, changeSetId: set, selections: ["b"]))
        }
        #expect(f.read("b") == nil)
        await expectAviary(.invalidState) {
            try await f.service.discard(ChangeSetRef(runId: f.run.rawValue, changeSetId: set))
        }
        await expectAviary(.invalidState) {
            try await f.service.undo(ApplyRef(runId: f.run.rawValue, applyId: applyId))
        }
        #expect(f.read("a") == "agent\n")
        #expect(try await f.decision(set, "b") == .pending)
        do {
            _ = try await f.service.discard(ChangeSetRef(runId: f.run.rawValue, changeSetId: set))
        } catch {
            #expect(error.message.hasPrefix(ChangeSetSummary.carriedText))
        }
    }

    @Test func aSetIsCarriedOnceAndADecidedSetNever() async throws {
        let f = try await ServiceFixture()
        let (_, _, _) = try await carried(f)
        let third = try await f.otherRun()
        await expectAviary(.invalidState) {
            try await f.service.carry(source: f.run, into: third)
        }
        let g = try await ServiceFixture()
        let set = try await g.changeSet([g.added("x")])
        _ = try await g.service.discard(ChangeSetRef(runId: g.run.rawValue, changeSetId: set))
        let into = try await g.otherRun()
        await expectAviary(.invalidState) {
            try await g.service.carry(source: g.run, into: into)
        }
        #expect(try await status(g, g.run) == .discarded)
    }

    @Test func decisionsBecomeMovesOfTheBaseOrTheWorkingCopy() {
        let run = RunID(generator: ULIDGenerator())
        func row(_ path: String, _ decision: ChangeDecision, old: String? = nil) -> Change {
            Change(
                changesetId: "s", path: path, kind: old == nil ? .modified : .renamed,
                oldPath: old, decision: decision)
        }
        let carry = ChangeService.workspaceCarry(
            source: run,
            rows: [
                row("applied", .applied), row("new", .applied, old: "old"),
                row("discarded", .discarded), row("skipped", .skipped),
                row("pending", .pending), row("held", .held),
            ])
        #expect(carry.baseFromHead == ["applied", "new", "old"])
        #expect(carry.workFromBase == ["discarded", "skipped"])
    }

    @Test func aRunWithoutAChangeSetGivesTheChangesBack() async throws {
        let f = try await ServiceFixture()
        let (_, into, _) = try await carried(f)
        _ = await f.service.settleCarry(run: into)
        #expect(try await status(f, f.run) == .partial)
        #expect(try await f.database.read { try $0.carriedInto(runId: f.run) } == nil)

        // Carried again, into a run that made its change set: it stays carried.
        let again = try await f.otherRun()
        _ = try await f.service.carry(source: f.run, into: again)
        _ = try await f.changeSet([f.added("c")], run: again)
        _ = await f.service.settleCarry(run: again)
        #expect(try await status(f, f.run) == .carried)
    }

    static func succeeds(_ body: @Sendable () async throws -> Void) async -> Bool {
        do {
            try await body()
            return true
        } catch {
            return false
        }
    }

    func delete(_ f: ServiceFixture, _ run: RunID) async throws {
        _ = try await f.service.deleteRun(DeleteRunRequest(runId: run.rawValue))
    }

    @Test func deletingTheResumedRunGivesTheChangesBack() async throws {
        let f = try await ServiceFixture()
        let (_, into, _) = try await carried(f)
        await f.service.carryBuilt(into: into)
        try await delete(f, into)
        #expect(try await status(f, f.run) == .partial)
        #expect(try await f.database.read { try $0.carriedInto(runId: f.run) } == nil)
    }

    /// Review S1: a resumed run that applied a carried change keeps the source carried when it
    /// is deleted, so the person is not asked about that change again.
    @Test func deletingAResumedRunThatAppliedKeepsTheSourceCarried() async throws {
        let f = try await ServiceFixture()
        let (_, into, _) = try await carried(f)
        await f.service.carryBuilt(into: into)
        let next = try await f.changeSet([f.added("b")], run: into)
        try await f.database.write { db in
            try db.setDecisions(changesetId: next, paths: ["b"], to: .applied, at: 2)
        }
        try await delete(f, into)
        #expect(try await status(f, f.run) == .carried)
    }

    /// Review S1: S carried into T1, T1 carried into T2. Deleting T1 hands S on to T2, which
    /// holds the changes now; S never shows them as open again.
    @Test func deletingTheMiddleOfAChainHandsTheSourceOn() async throws {
        let f = try await ServiceFixture()
        let (_, middle, _) = try await carried(f)
        await f.service.carryBuilt(into: middle)
        _ = try await f.changeSet([f.added("b")], run: middle)
        let last = try await f.otherRun()
        _ = try await f.service.carry(source: middle, into: last)
        await f.service.carryBuilt(into: last)
        try await delete(f, middle)
        #expect(try await status(f, f.run) == .carried)
        #expect(try await f.database.read { try $0.carriedInto(runId: f.run) } == last)
        // Deleting the last one, which decided nothing, gives S its changes back.
        try await delete(f, last)
        #expect(try await status(f, f.run) == .partial)
    }

    /// Review B1: while a new run is built from the source's copies, the source can't be
    /// deleted; once built, it can. Delete and resume race: never both.
    @Test func theSourceCannotBeDeletedWhileTheNewRunIsBuilt() async throws {
        let f = try await ServiceFixture()
        let (_, into, _) = try await carried(f)
        await expectAviary(.invalidState) { try await delete(f, f.run) }
        #expect(FileManager.default.fileExists(atPath: f.baseline))
        await f.service.carryBuilt(into: into)
        try await delete(f, f.run)

        for _ in 0..<5 {
            let g = try await ServiceFixture()
            _ = try await g.changeSet([g.added("b")])
            let target = try await g.otherRun()
            async let carried = Self.succeeds {
                _ = try await g.service.carry(source: g.run, into: target)
            }
            async let deleted = Self.succeeds { try await delete(g, g.run) }
            let (carryOK, deleteOK) = await (carried, deleted)
            #expect(!(carryOK && deleteOK), "the source was deleted while a run was built from it")
            #expect(carryOK || deleteOK, "both were refused")
        }
    }

    @Test func aFailedBuildReleasesTheCarry() async throws {
        let f = try await ServiceFixture()
        let set = try await f.changeSet([f.added("b")])
        let into = try await f.otherRun()
        _ = try await f.service.carry(source: f.run, into: into)
        await f.service.releaseCarry(into: into)
        #expect(try await status(f, f.run) == .pending)
        // Decisions work again.
        _ = try await f.service.discard(ChangeSetRef(runId: f.run.rawValue, changeSetId: set))
    }

    /// Review N1: a decided row with a file name that is not text refuses the resume early.
    @Test func aNameThatIsNotTextRefusesTheCarryEarly() async throws {
        let f = try await ServiceFixture()
        var odd = f.added("b")
        odd.path = DiffPath.storedPrefix + Data([0xFF, 0xFE]).base64EncodedString()
        odd.decision = .applied
        _ = try await f.changeSet([f.added("a"), odd])
        let problem = await f.service.carryProblem(source: f.run)
        #expect(problem?.contains("not valid text") == true)
    }

    @Test func textNamesAreNotRefused() async throws {
        let f = try await ServiceFixture()
        var done = f.added("a")
        done.decision = .applied
        _ = try await f.changeSet([done, f.added("b")])
        #expect(await f.service.carryProblem(source: f.run) == nil)
    }

    /// Review N3: a busy project gives the resume its own message, and changes nothing.
    @Test func aBusyProjectGivesTheResumeItsOwnMessage() async throws {
        let f = try await ServiceFixture()
        _ = try await f.changeSet([f.added("b")])
        let into = try await f.otherRun()
        let (_, project) = try await f.service.loadRun(f.run)
        let key = ChangeService.rootKey(project, run: f.run)
        try await f.service.claim(key)
        do {
            _ = try await f.service.carry(source: f.run, into: into)
            Issue.record("the carry was not refused")
        } catch {
            #expect(error.code == .invalidState)
            #expect(
                error.message
                    == "The run \(f.run.rawValue) can't be resumed right now: an apply, Undo or "
                    + "discard of this project is still running. Try again when it has ended.")
        }
        await f.service.release(key)
        #expect(try await status(f, f.run) == .pending)
    }

    /// Review N2: the incomplete warning follows the carry, and goes when the carry is undone.
    @Test func theIncompleteWarningFollowsTheCarry() async throws {
        let f = try await ServiceFixture()
        let set = try await f.changeSet([f.added("a")], incomplete: true)
        let into = try await f.otherRun()
        let own = try await f.changeSet([f.added("c")], run: into)
        #expect(try await f.service.changeSets(run: into).first?.warning == nil)
        _ = try await f.service.carry(source: f.run, into: into)
        let page = try await f.service.changeSet(
            ChangeSetRequest(runId: into.rawValue, changeSetId: own))
        #expect(page.summary.warning == ChangeSetWarning.incomplete)
        #expect(
            try await f.service.changeSets(run: into).first?.warning == ChangeSetWarning.incomplete)
        // The source's own summary is as before.
        #expect(
            try await f.service.changeSet(
                ChangeSetRequest(runId: f.run.rawValue, changeSetId: set)
            ).summary.warning == ChangeSetWarning.incomplete)
        await f.service.releaseCarry(into: into)
        #expect(try await f.service.changeSets(run: into).first?.warning == nil)
    }

    @Test func aCompleteSourceLeavesNoWarning() async throws {
        let f = try await ServiceFixture()
        _ = try await f.changeSet([f.added("a")])
        let into = try await f.otherRun()
        _ = try await f.changeSet([f.added("c")], run: into)
        _ = try await f.service.carry(source: f.run, into: into)
        #expect(try await f.service.changeSets(run: into).first?.warning == nil)
    }
}
