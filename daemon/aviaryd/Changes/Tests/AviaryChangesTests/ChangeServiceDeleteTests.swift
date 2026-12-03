import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryChanges

/// Ruling E80 at the service: the interrupted-apply refusal, and the delete of a finished run.
@Suite struct ChangeServiceDeleteTests {
    /// Security negative test: while an apply of the run is interrupted, delete is refused and
    /// the run, its change set and its folder stay. After Finish it can be deleted.
    @Test func anInterruptedApplyRefusesTheDelete() async throws {
        let stop = Mutex(true)
        let faults = ApplyFaults(stop: { step in step == .beforeEnd && stop.withLock { $0 } })
        let f = try await ServiceFixture(faults: faults)
        let set = try await f.changeSet([f.added("x")])
        let run = f.run.rawValue
        await expectAviary(.internal) {
            try await f.service.apply(
                ApplyChangesRequest(runId: run, changeSetId: set, selections: ["x"]))
        }
        await expectAviary(.invalidState) {
            try await f.service.deleteRun(DeleteRunRequest(runId: run))
        }
        let kept = try await f.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM runs WHERE id = ?", arguments: [run])
        }
        #expect(kept == 1)
        #expect(FileManager.default.fileExists(atPath: f.data.runFolder(f.run).path))
        // After Finish the run can be deleted.
        stop.withLock { $0 = false }
        let applyId = try #require(await f.service.interruptedApplies(f.run).first?.applyId)
        _ = try await f.service.resumeApply(
            ResumeApplyRequest(runId: run, applyId: applyId, choice: .finish))
        _ = try await f.service.deleteRun(DeleteRunRequest(runId: run))
        #expect(try await runCount(f, run) == 0)
        #expect(!FileManager.default.fileExists(atPath: f.data.runFolder(f.run).path))
        #expect(f.read("x") == "new\n")
    }

    /// Review L4: a delete of a finished run through the service removes its rows and folder
    /// and leaves the project folder alone.
    @Test func aFinishedRunIsDeleted() async throws {
        let f = try await ServiceFixture()
        f.put("kept", "mine\n", in: f.project)
        try await f.changeSet([f.added("x")])
        let reply = try await f.service.deleteRun(DeleteRunRequest(runId: f.run.rawValue))
        #expect(reply.runId == f.run.rawValue)
        #expect(try await runCount(f, f.run.rawValue) == 0)
        #expect(!FileManager.default.fileExists(atPath: f.data.runFolder(f.run).path))
        #expect(f.read("kept") == "mine\n")
        #expect(f.read("x") == nil)
    }

    /// Security negative test (review H1): while an apply, Undo or discard holds the project
    /// root, a delete of the run is refused before any row or file goes.
    @Test func aDeleteIsRefusedWhileTheRootIsClaimed() async throws {
        let f = try await ServiceFixture()
        try await f.changeSet([f.added("x")])
        let (_, project) = try await f.service.loadRun(f.run)
        let key = ChangeService.rootKey(project, run: f.run)
        try await f.service.claim(key)
        await expectAviary(.invalidState) {
            try await f.service.deleteRun(DeleteRunRequest(runId: f.run.rawValue))
        }
        await f.service.release(key)
        #expect(try await runCount(f, f.run.rawValue) == 1)
        #expect(FileManager.default.fileExists(atPath: f.data.runFolder(f.run).path))
    }

    /// Security negative test (review H1): while a delete of the run is in progress, apply,
    /// discard and Undo of it are refused, and the project folder is not written.
    @Test func writesAreRefusedWhileADeleteRuns() async throws {
        let f = try await ServiceFixture()
        let set = try await f.changeSet([f.added("x")])
        let run = f.run.rawValue
        let service = f.service
        let gate = StepGate()
        await service.setDeleteHold { gate.hold() }
        let delete = Task { try await service.deleteRun(DeleteRunRequest(runId: run)) }
        await gate.waitEntered()
        await expectAviary(.invalidState) {
            try await service.apply(
                ApplyChangesRequest(runId: run, changeSetId: set, selections: ["x"]))
        }
        await expectAviary(.invalidState) {
            try await service.discard(ChangeSetRef(runId: run, changeSetId: set))
        }
        gate.open()
        _ = try await delete.value
        #expect(f.read("x") == nil)
        #expect(try await runCount(f, run) == 0)
    }

    /// Security negative test (review H1): a write that claims the root after the run's delete
    /// is refused even though it read the run before.
    @Test func aWriteAfterTheDeleteOfItsRunIsRefused() async throws {
        let f = try await ServiceFixture()
        try await f.changeSet([f.added("x")])
        _ = try await f.service.deleteRun(DeleteRunRequest(runId: f.run.rawValue))
        await expectAviary(.invalidState) { try await f.service.refuseDeleting(f.run) }
    }

    /// A hostile id is answered as unknown before any path is built.
    @Test func aHostileIdIsNotFound() async throws {
        let f = try await ServiceFixture()
        for id in ["../../x", "", "run_x", "/"] {
            await expectAviary(.notFound) {
                try await f.service.deleteRun(DeleteRunRequest(runId: id))
            }
        }
    }
}

private func runCount(_ f: ServiceFixture, _ run: String) async throws -> Int {
    try await f.database.read { db in
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM runs WHERE id = ?", arguments: [run]) ?? 0
    }
}
