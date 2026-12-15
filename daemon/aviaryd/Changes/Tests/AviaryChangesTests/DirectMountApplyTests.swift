import AviaryKit
import AviaryStorage
import Foundation
import Testing

@testable import AviaryChanges

/// Spec 9.12: a Direct mount run has no Review, Apply or Undo (shared folder plan, W2).
@Suite struct DirectMountApplyTests {
    static func directRun(_ f: ServiceFixture) async throws -> RunID {
        let id = RunID(generator: ULIDGenerator())
        var row = ServiceFixture.runRow(id, project: f.project)
        row.filesystemMode = .direct
        row.changeStatus = .direct
        try await f.database.write { [row] db in try db.insertRun(row) }
        return id
    }

    /// Security negative test: an apply of a Direct mount run is refused with the plan's
    /// sentence, even when the database holds a change set for it, and nothing is written.
    @Test func anApplyIsRefused() async throws {
        let f = try await ServiceFixture()
        let run = try await Self.directRun(f)
        let set = try await f.changeSet([f.modified("a.txt")], run: run)
        do {
            _ = try await f.service.apply(
                ApplyChangesRequest(
                    runId: run.rawValue, changeSetId: set, selections: ["a.txt"],
                    resolutions: [:]))
            Issue.record("the apply of a Direct mount run was not refused")
        } catch {
            #expect(error.message == ChangeService.directNoReviewMessage)
        }
        #expect(f.read("a.txt") != "agent\n")
    }

    /// Security negative test: an Undo of a Direct mount run is refused the same way.
    @Test func anUndoIsRefused() async throws {
        let f = try await ServiceFixture()
        let run = try await Self.directRun(f)
        do {
            _ = try await f.service.undo(ApplyRef(runId: run.rawValue, applyId: "apply-1"))
            Issue.record("the Undo of a Direct mount run was not refused")
        } catch {
            #expect(error.message == ChangeService.directNoReviewMessage)
        }
    }

    /// Security negative test: the live change set of a running Direct mount run is never
    /// listed, even with a share workspace there to diff, and no live set is stored.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func theLiveListingIsSkipped() async throws {
        let f = try await ServiceFixture(helper: true)
        let vm: VMID = "vm-001"
        let run = f.run
        try await f.database.write { db in
            try db.execute(
                sql: "UPDATE runs SET state = 'running', vmId = ?, filesystemMode = 'direct' "
                    + "WHERE id = ?",
                arguments: [vm.rawValue, run.rawValue])
        }
        let head = try f.data.shareWorkspace(vm).path
        try FileManager.default.createDirectory(atPath: head, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: head + "/new.txt", contents: Data("x".utf8))
        await f.service.setLiveGap(.zero)
        let line = await f.service.refreshLive(run: run, turn: 1)
        #expect(line?.contains(ChangeService.directNoReviewMessage) == true)
        #expect(try await f.service.changeSets(run: run).isEmpty)
        do {
            _ = try await f.service.apply(
                ApplyChangesRequest(
                    runId: run.rawValue, changeSetId: "live-" + run.rawValue,
                    selections: ["new.txt"], resolutions: [:], liveTurn: 1))
            Issue.record("the live apply of a Direct mount run was not refused")
        } catch {
            #expect(error.message == ChangeService.directNoReviewMessage)
        }
    }
}
