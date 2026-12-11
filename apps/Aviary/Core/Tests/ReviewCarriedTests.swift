import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Migration 11: the Changes of a run that was resumed with them undecided are shown as
/// carried, and Apply, Discard and Undo are off with that reason.
@MainActor
@Suite struct ReviewCarriedTests {
    func model(carriedInto: String?) async -> ReviewModel {
        let client = FakeChangesClient()
        let summary = ChangeSetSummary(
            changeSet: ChangeSet(
                id: "cs1", runId: RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!,
                checkpointN: 1, state: .partial, createdAt: 1),
            total: 2, undoableApplyId: "apply-1", carriedInto: carriedInto)
        let rows = [
            ChangeRow(
                change: Change(
                    changesetId: "cs1", path: "a.txt", kind: .modified,
                    baseHash: "sha256:aaaaaaaaaaaaaaaa", agentHash: "sha256:bbbbbbbbbbbbbbbb")),
            ChangeRow(
                change: Change(
                    changesetId: "cs1", path: "b.txt", kind: .added,
                    agentHash: "sha256:cccccccccccccccc", decision: .applied)),
        ]
        client.set(summary: summary, rows: rows)
        let model = ReviewModel(runId: "r1", client: client, timeZone: TimeZone(identifier: "UTC")!)
        await model.load()
        return model
    }

    @Test func aCarriedSetIsShownWithItsReasonAndCannotBeDecided() async {
        let carried = await model(carriedInto: "run_01HZX3K5M7N9P2Q4R6S8T0V2W5")
        #expect(carried.isCarried)
        #expect(carried.carriedNote == "Carried into the resumed run")
        #expect(carried.applyBlockedReason == "Carried into the resumed run")
        #expect(!carried.selection.isEmpty)
        #expect(!carried.canApply)
        #expect(!carried.canDiscard)
        #expect(!carried.canUndo)
    }

    @Test func theSameSetNotCarriedCanBeDecided() async {
        let open = await model(carriedInto: nil)
        #expect(!open.isCarried)
        #expect(open.carriedNote == nil)
        #expect(open.applyBlockedReason == nil)
        #expect(open.canApply)
        #expect(open.canDiscard)
        #expect(open.canUndo)
    }

    /// Review S3: the Review page shows a carried set as Carried, not open.
    @Test func theReviewListShowsACarriedSetAsNotOpen() {
        func summary(_ carried: String?) -> ChangeSetSummary {
            ChangeSetSummary(
                changeSet: ChangeSet(
                    id: "cs1", runId: RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!,
                    checkpointN: 1, state: .pending, createdAt: 1),
                total: 1, carriedInto: carried)
        }
        let carried = ReviewListState(summary("run_01HZX3K5M7N9P2Q4R6S8T0V2W5"))
        #expect(carried == .carried)
        #expect(!carried.isOpen)
        #expect(carried.title == "Carried")
        #expect(ReviewListState(summary(nil)) == .pending)
    }
}
