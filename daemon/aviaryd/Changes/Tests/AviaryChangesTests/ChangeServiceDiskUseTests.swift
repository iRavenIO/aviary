import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Foundation
import GRDB
import Testing

@testable import AviaryChanges

/// At the service: `runDiskUse` measures an ended run, stores the size and returns
/// it, and refuses an unknown, an active or a deleted run.
@Suite(.ownThreads) struct ChangeServiceDiskUseTests {
    @Test func anEndedRunIsMeasuredAndTheSizeIsStored() async throws {
        let f = try await ServiceFixture()
        f.put("a.txt", String(repeating: "x", count: 64 * 1024), in: f.checkpoint)
        let reply = try await f.service.runDiskUse(f.run)
        #expect(reply.runId == f.run.rawValue)
        #expect(reply.diskBytes >= 64 * 1024)
        #expect(reply.diskApparentBytes >= 64 * 1024)
        let run = f.run
        let stored = try await f.database.read { try $0.run(id: run) }
        #expect(stored?.diskBytes == reply.diskBytes)
        #expect(stored?.diskApparentBytes == reply.diskApparentBytes)
        #expect(stored?.diskMeasuredAt == reply.measuredAt)
    }

    /// Security negative test: an id the daemon never made, or one with no row, is `notFound`.
    @Test func anUnknownRunIsNotFound() async throws {
        let f = try await ServiceFixture()
        await expectAviary(.notFound) {
            try await f.service.runDiskUse(RunID(generator: ULIDGenerator()))
        }
    }

    /// Security negative test: a run that is not over is refused and nothing is stored.
    @Test func anActiveRunIsRefused() async throws {
        let f = try await ServiceFixture()
        let run = f.run
        try await f.database.write {
            try $0.execute(
                sql: "UPDATE runs SET state = 'running' WHERE id = ?", arguments: [run.rawValue])
        }
        await expectAviary(.invalidState) { try await f.service.runDiskUse(run) }
        let stored = try await f.database.read { try $0.run(id: run) }
        #expect(stored?.diskMeasuredAt == nil)
    }

    /// Security negative test: while a delete of the run is in progress the measure is refused,
    /// and after it the run is unknown.
    @Test func aRunBeingDeletedIsRefused() async throws {
        let f = try await ServiceFixture()
        let run = f.run
        let service = f.service
        let gate = StepGate()
        await service.setDeleteHold { gate.hold() }
        let delete = Task { try await service.deleteRun(.authorised(run.rawValue)) }
        await gate.waitEntered()
        await expectAviary(.invalidState) { try await service.runDiskUse(run) }
        gate.open()
        _ = try await delete.value
        await expectAviary(.invalidState) { try await service.runDiskUse(run) }
    }
}
