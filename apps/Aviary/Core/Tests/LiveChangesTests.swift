import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@MainActor @Suite struct LiveChangesTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static func row(
        _ path: String, seen: EpochMicroseconds? = nil, turn: Int? = nil
    ) -> ChangeRow {
        ChangeRow(
            change: Change(
                changesetId: "live", path: path, kind: .modified, flags: [], reason: nil,
                baseHash: "sha256:aaaaaaaaaaaaaaaa", agentHash: "sha256:bbbbbbbbbbbbbbbb",
                decision: .pending),
            firstSeen: seen.map { ChangeFirstSeen(ts: $0, turn: turn) })
    }

    private static func summary(
        live: Bool, total: Int, applicable: Bool? = nil, turn: Int? = nil
    ) -> ChangeSetSummary {
        ChangeSetSummary(
            changeSet: ChangeSet(
                id: "live", runId: runId, checkpointN: live ? ChangeSet.liveCheckpointN : 1,
                state: .pending, stats: ChangeSetStats(addedLines: 5, removedLines: 1),
                createdAt: 1_796_205_600_000_000),
            total: total, warning: nil, interrupted: [], undoableApplyId: nil,
            applicableLive: applicable, liveTurn: turn)
    }

    private func make(
        live: Bool = true, applicable: Bool? = nil, turn: Int? = nil, rows: [ChangeRow]
    ) async -> (ReviewModel, FakeChangesClient) {
        let client = FakeChangesClient()
        client.set(
            summary: Self.summary(
                live: live, total: rows.count, applicable: applicable, turn: turn),
            rows: rows)
        let model = ReviewModel(runId: Self.runId.rawValue, client: client)
        await model.load()
        return (model, client)
    }

    // MARK: A live change set

    /// While the agent works, Apply is off with the reason, and nothing is sent.
    @Test func aLiveSetIsNotAppliedWhileTheAgentWorksAndNeverDiscarded() async {
        let (model, client) = await make(rows: [Self.row("a.txt", seen: 1, turn: 1)])
        #expect(model.isLive && model.rows.count == 1)
        model.liveTurn = 2
        #expect(
            model.liveNote
                == "Changes so far (turn 2).")
        #expect(model.applyBlockedReason == ReviewModel.liveApplyReason)
        #expect(
            ReviewModel.liveApplyReason
                == "The agent is working. Apply is possible when this turn ends.")
        // Ticked by default, and still no Apply or Discard.
        #expect(!model.selection.isEmpty)
        #expect(!model.canApply && !model.canDiscard)
        await model.apply()
        await model.discard()
        #expect(client.applied.isEmpty)
        #expect(model.isLive && model.rows.count == 1)
        model.liveTurn = nil
        #expect(
            model.liveNote == "Changes so far.")
    }

    /// At a turn end the daemon marks the live set applicable; Apply sends the turn.
    @Test func aLiveSetAtATurnEndIsAppliedWithItsTurn() async {
        let (model, client) = await make(
            applicable: true, turn: 4, rows: [Self.row("a.txt", seen: 1, turn: 4)])
        #expect(model.isLive && model.isApplicableLive)
        #expect(model.applyBlockedReason == nil)
        #expect(model.liveNote == "Changes so far (turn 4).")
        #expect(model.canApply && !model.canDiscard)
        client.applyReply = ApplyResult(
            applyId: "ap1", status: .applied,
            rows: [ApplyRowResult(path: "a.txt", outcome: .applied, decision: .applied)],
            changeSet: Self.summary(live: true, total: 1, applicable: true, turn: 4))
        await model.apply()
        #expect(client.applied.count == 1)
        #expect(client.applied.first?.liveTurn == 4)
        #expect(client.applied.first?.selections == ["a.txt"])
    }

    /// An open window follows the trace. A turn end with a new listing turns Apply on with
    /// no reopening; a turn that begins turns it off.
    @Test func applyFollowsTheTurnsWithoutReopening() async {
        let rows = [Self.row("a.txt", seen: 1, turn: 1)]
        let (model, client) = await make(applicable: false, turn: 1, rows: rows)
        await model.follow(endedTurns: [1], liveMarker: 10, working: true)
        #expect(!model.canApply && model.applyBlockedReason == ReviewModel.liveApplyReason)

        client.set(
            summary: Self.summary(live: true, total: 1, applicable: true, turn: 2), rows: rows)
        await model.follow(endedTurns: [1, 2], liveMarker: 11, working: false)
        #expect(model.canApply && model.applyBlockedReason == nil)
        #expect(model.liveNote == "Changes so far (turn 2).")

        // The next turn begins: Apply goes off before the daemon says anything.
        await model.follow(endedTurns: [1, 2], liveMarker: 11, working: true)
        #expect(!model.canApply && model.applyBlockedReason == ReviewModel.liveApplyReason)
    }

    /// A list that is read again under the eyes of the person keeps what they unticked. A file that
    /// changed is not viewed any more, and one that did not keeps its mark.
    @Test func aReloadKeepsWhatWasUnticked() async {
        func row(_ path: String, _ hash: String) -> ChangeRow {
            var row = Self.row(path, seen: 1, turn: 1)
            row.change.agentHash = hash
            return row
        }
        let (model, client) = await make(
            applicable: true, turn: 1,
            rows: [row("a.txt", "1"), row("b.txt", "1"), row("c.txt", "1")])
        await model.follow(endedTurns: [1], liveMarker: 10, working: false)
        #expect(model.selection == ["a.txt", "b.txt", "c.txt"])
        model.toggle("a.txt")
        model.setViewed("b.txt", true)
        model.setViewed("c.txt", true)

        client.set(
            summary: Self.summary(live: true, total: 4, applicable: true, turn: 2),
            rows: [row("a.txt", "2"), row("b.txt", "2"), row("c.txt", "1"), row("d.txt", "1")])
        await model.follow(endedTurns: [1, 2], liveMarker: 11, working: false)
        #expect(model.selection == ["b.txt", "c.txt", "d.txt"])
        #expect(!model.isViewed("b.txt") && model.isViewed("c.txt"))
    }

    @Test func aFinalSetIsAsBefore() async {
        let (model, _) = await make(live: false, rows: [Self.row("a.txt")])
        #expect(!model.isLive && model.liveNote == nil && model.canApply && model.canDiscard)
        #expect(model.applyBlockedReason == nil)
    }

    @Test func theDiffOfALiveSetAsksForCheckpointZero() async {
        let (live, client) = await make(rows: [Self.row("a.txt")])
        client.diffs["a.txt"] = FileDiffReply(path: "a.txt", hunks: [])
        await live.show("a.txt")
        #expect(client.diffRequests.last?.checkpoint == 0)
        let (final, finalClient) = await make(live: false, rows: [Self.row("a.txt")])
        finalClient.diffs["a.txt"] = FileDiffReply(path: "a.txt", hunks: [])
        await final.show("a.txt")
        #expect(finalClient.diffRequests.last?.checkpoint == 1)
    }

    @Test func eachFileShowsItsTurnWhenKnown() {
        #expect(ReviewModel.turnText(Self.row("a", seen: 5, turn: 2)) == "Turn 2")
        #expect(ReviewModel.turnText(Self.row("a", seen: 5)) == nil)
        #expect(ReviewModel.turnText(Self.row("a")) == nil)
    }

    // MARK: The turns that ended

    private static func step(
        _ id: Int, _ kind: EventKind, turn: Int, stop: String? = nil, side: Bool = false
    ) -> Event {
        var attrs: [String: RecordJSON] = ["turn": .int(Int64(turn))]
        if let stop { attrs["stopReason"] = .string(stop) }
        if side { attrs["side"] = .int(1) }
        return Event(
            runId: runId, id: id, ts: EpochMicroseconds(id) * 1_000_000, kind: kind,
            source: .hostGateway, trust: .agent, summary: "s", status: .ok, attrs: .object(attrs))
    }

    @Test func aTurnEndsWithAnEndTurnCallOrWhenTheNextBegins() {
        #expect(LiveChanges.endedTurns(events: []).isEmpty)
        let running = [
            Self.step(1, .user, turn: 1), Self.step(2, .context, turn: 1, stop: "tool_use"),
        ]
        #expect(LiveChanges.endedTurns(events: running).isEmpty)
        let ended = running + [Self.step(3, .context, turn: 1, stop: "end_turn")]
        #expect(LiveChanges.endedTurns(events: ended) == [1])
        let next = ended + [Self.step(4, .user, turn: 2)]
        #expect(LiveChanges.endedTurns(events: next) == [1])
        let two = next + [Self.step(5, .context, turn: 2, stop: "end_turn")]
        #expect(LiveChanges.endedTurns(events: two) == [1, 2])
        // A side call does not end a turn.
        #expect(
            LiveChanges.endedTurns(
                events: running + [Self.step(6, .context, turn: 1, stop: "end_turn", side: true)]
            ).isEmpty)
    }

    @Test func theTabReadsAgainWhenATurnEndsAndNotOtherwise() async {
        let client = FakeChangesClient()
        client.set(
            summary: Self.summary(live: true, total: 1), rows: [Self.row("a.txt", seen: 1, turn: 1)]
        )
        let tab = RunChangesTabModel(runId: Self.runId.rawValue, client: client)
        // Nothing is read before the tab is opened.
        await tab.sync(endedTurns: [1])
        #expect(client.pageRequests.isEmpty)
        await tab.show(endedTurns: [1])
        #expect(client.pageRequests.count == 1 && tab.review?.liveTurn == 1 && tab.liveCount == 1)
        await tab.sync(endedTurns: [1])
        #expect(client.pageRequests.count == 1)
        client.set(
            summary: Self.summary(live: true, total: 2),
            rows: [Self.row("a.txt", seen: 1, turn: 1), Self.row("b.txt", seen: 9, turn: 2)])
        await tab.sync(endedTurns: [1, 2])
        #expect(client.pageRequests.count == 2 && tab.liveCount == 2 && tab.review?.liveTurn == 2)
    }

    // MARK: The selected range

    @Test func aRangeFiltersByTheTimeAFileWasFirstSeen() {
        let range = TraceTimeRange(start: 10, end: 20)
        #expect(LiveChanges.matches(row: Self.row("a", seen: 15), range: range, writes: []))
        #expect(LiveChanges.matches(row: Self.row("a", seen: 10), range: range, writes: []))
        #expect(!LiveChanges.matches(row: Self.row("a", seen: 21), range: range, writes: []))
        #expect(!LiveChanges.matches(row: Self.row("a", seen: 9), range: range, writes: []))
    }

    @Test func withoutATimeTheToolCallsOfTheRangeDecide() {
        let write = FileWrite(
            id: 1, ts: 12, endTs: 14, tool: "Edit", path: "/work/p/src/a.swift", isMemory: false,
            edit: .unknown(reason: ""), hasBlob: false)
        let range = TraceTimeRange(start: 10, end: 20)
        #expect(LiveChanges.matches(row: Self.row("src/a.swift"), range: range, writes: [write]))
        #expect(!LiveChanges.matches(row: Self.row("src/b.swift"), range: range, writes: [write]))
        #expect(
            !LiveChanges.matches(
                row: Self.row("src/a.swift"), range: TraceTimeRange(start: 30, end: 40),
                writes: [write]))
        // The time on the row wins over the tool calls.
        #expect(
            !LiveChanges.matches(
                row: Self.row("src/a.swift", seen: 99), range: range, writes: [write]))
    }

    @Test func theListFollowsTheRowFilterAndCountsHiddenTicks() async {
        let (model, _) = await make(rows: [
            Self.row("a.txt", seen: 15, turn: 1), Self.row("b.txt", seen: 50, turn: 2),
        ])
        let range = TraceTimeRange(start: 10, end: 20)
        model.rowFilter = { LiveChanges.matches(row: $0, range: range, writes: []) }
        #expect(model.groups.flatMap(\.rows).map(\.change.path) == ["a.txt"])
        #expect(model.filterNote?.hasPrefix("Showing 1 of 2 files") == true)
        model.rowFilter = nil
        #expect(model.groups.flatMap(\.rows).count == 2 && model.filterNote == nil)
    }
}
