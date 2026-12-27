import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@MainActor @Suite struct RunChangesTabTests {
    private static let runId = "run_01HZX3K5M7N9P2Q4R6S8T0V2W4"

    private static func rows() -> [ChangeRow] {
        ["a.txt", "b.txt"].map {
            ChangeRow(
                change: Change(
                    changesetId: "cs1", path: $0, kind: .modified, flags: [], reason: nil,
                    baseHash: "sha256:aaaaaaaaaaaaaaaa", agentHash: "sha256:bbbbbbbbbbbbbbbb",
                    decision: .pending))
        }
    }

    private static func summary(total: Int) -> ChangeSetSummary {
        ChangeSetSummary(
            changeSet: ChangeSet(
                id: "cs1", runId: RunID(rawValue: runId)!, checkpointN: 1, state: .pending,
                stats: ChangeSetStats(addedLines: 3, removedLines: 1),
                createdAt: 1_796_205_600_000_000),
            total: total, warning: nil, interrupted: [], undoableApplyId: nil)
    }

    @Test func theLabelCountsTheFilesThatWait() {
        #expect(RunChangesTabText.title(toReview: 0) == "Changes")
        #expect(RunChangesTabText.title(toReview: 2) == "Changes (2)")
    }

    @Test func noDaemonMeansOneSentence() async {
        let model = RunChangesTabModel(runId: Self.runId, client: nil)
        await model.show()
        #expect(model.review == nil)
        #expect(model.unavailableText == RunChangesTabText.notAvailable)
    }

    @Test func showingTheTabLoadsTheReviewModelOnce() async {
        let client = FakeChangesClient()
        client.set(summary: Self.summary(total: 2), rows: Self.rows())
        let model = RunChangesTabModel(runId: Self.runId, client: client)
        #expect(model.review == nil && model.unavailableText == nil)
        await model.show()
        let first = model.review
        #expect(first?.rows.map(\.change.path) == ["a.txt", "b.txt"])
        await model.show()
        #expect(model.review === first)
    }

    @Test func aDecisionTellsTheRunsList() async {
        let client = FakeChangesClient()
        client.set(summary: Self.summary(total: 2), rows: Self.rows())
        client.discardReply = Self.summary(total: 2)
        var told = 0
        let model = RunChangesTabModel(runId: Self.runId, client: client, didChange: { told += 1 })
        await model.show()
        await model.review?.discard()
        #expect(told >= 1)
    }

    @Test func theChangesCanBeLimitedToTheFilesOfASelectedRange() async {
        let client = FakeChangesClient()
        client.set(summary: Self.summary(total: 2), rows: Self.rows())
        let model = RunChangesTabModel(runId: Self.runId, client: client)
        await model.show()
        let review = try! #require(model.review)
        #expect(review.filterNote == nil && review.groups.flatMap(\.rows).count == 2)
        review.pathFilter = { $0 == "a.txt" }
        #expect(review.groups.flatMap(\.rows).map(\.change.path) == ["a.txt"])
        #expect(review.filterNote?.hasPrefix("Showing 1 of 2 files") == true)
        // A ticked file that is hidden is still counted by Apply, and the note says so.
        #expect(review.filterNote?.contains("hidden and still counted by Apply") == true)
        review.pathFilter = nil
        #expect(review.groups.flatMap(\.rows).count == 2)
    }

    @Test func theLiveMarkerIsTheNewestLiveCheckpoint() {
        func checkpoint(_ id: Int, live: String?) -> Event {
            Event(
                runId: RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!, id: id,
                ts: EpochMicroseconds(id), kind: .checkpoint,
                source: .hostShare, trust: .host, summary: "c", status: .ok,
                attrs: .object(live.map { ["live": .string($0)] } ?? [:]))
        }
        #expect(LiveChanges.liveMarker(events: []) == nil)
        let events = [
            checkpoint(4, live: "true"), checkpoint(9, live: "true"), checkpoint(11, live: nil),
        ]
        #expect(LiveChanges.liveMarker(events: events) == 9)
    }

    @Test func aNewMarkerReadsTheSetAgain() async {
        let client = FakeChangesClient()
        client.set(summary: Self.summary(total: 2), rows: Self.rows())
        let model = RunChangesTabModel(runId: Self.runId, client: client)
        await model.sync(liveMarker: 5)
        #expect(client.pageRequests.isEmpty)
        await model.show(liveMarker: 5)
        let first = client.pageRequests.count
        await model.sync(liveMarker: 5)
        #expect(client.pageRequests.count == first)
        await model.sync(liveMarker: nil)
        #expect(client.pageRequests.count == first)
        await model.sync(liveMarker: 6)
        #expect(client.pageRequests.count >= first)
    }

    @Test func theEmptyTextSaysWhenALiveRunShowsItsChanges() {
        #expect(RunChangesTabText.noChanges.contains("ends a turn"))
    }
}
