import AviaryKit
import Foundation
import Observation

/// The wording of the Changes tab of a run's page.
public enum RunChangesTabText {
    public static let noChanges =
        "No changes to show. While a run is live, its changes show here each time the agent "
        + "ends a turn."
    public static let notAvailable = "Aviary's background service is not available."

    /// "Changes", or "Changes (2)" while two files wait for a decision.
    public static func title(toReview: Int) -> String {
        toReview > 0 ? "Changes (\(toReview))" : "Changes"
    }
}

/// What the Changes tab needs from the trace for the live change set of a running run.
public enum LiveChanges {
    /// The numbers of the turns that have ended: a turn whose model call stopped with
    /// `end_turn`, and every turn before the newest one (it ended, or the next could not begin).
    /// Side calls do not count.
    public static func endedTurns(events: [Event]) -> [Int] {
        var ended = Set<Int>()
        var newest = 0
        for event in events where !SessionUse.isSide(event) {
            guard let turn = EventRows.intAttr(event, TraceKeys.turn), turn > 0 else { continue }
            newest = max(newest, turn)
            if event.kind == .context, EventRows.textAttr(event, TraceKeys.stopReason) == "end_turn"
            {
                ended.insert(turn)
            }
        }
        if newest > 1 { ended.formUnion(1..<newest) }
        return ended.sorted()
    }

    /// The id of the newest `checkpoint` event the daemon wrote when it stored a live change set
    /// (attribute `live` is "true"); nil when there is none.
    /// The newest turn of the trace has not ended: its model call has not
    /// stopped with `end_turn` yet. Side calls do not count.
    public static func isWorking(events: [Event]) -> Bool {
        var newest = 0
        var ended = false
        for event in events where !SessionUse.isSide(event) {
            guard let turn = EventRows.intAttr(event, TraceKeys.turn), turn > 0 else { continue }
            if turn > newest {
                newest = turn
                ended = false
            }
            if turn == newest, event.kind == .context,
                EventRows.textAttr(event, TraceKeys.stopReason) == "end_turn"
            {
                ended = true
            }
        }
        return newest > 0 && !ended
    }

    public static func liveMarker(events: [Event]) -> Int64? {
        events.filter {
            $0.kind == .checkpoint && EventRows.textAttr($0, "live") == "true"
        }.map { Int64($0.id) }.max()
    }

    /// Whether a changed file belongs to the selected time. The time the daemon first saw the
    /// file changed decides when the row carries it; else a tool call of the range that touched
    /// the file does (the way of the Memory and Files lanes).
    public static func matches(row: ChangeRow, range: TraceTimeRange, writes: [FileWrite]) -> Bool {
        if let seen = row.firstSeenAt { return range.start <= seen && seen <= range.end }
        return writes.contains {
            range.overlaps(from: $0.ts, to: $0.endTs) && $0.touches(changePath: row.change.path)
        }
    }
}

/// The Changes tab of one run. It holds the same `ReviewModel` as the Review window, so the
/// change sets, the diff, Apply, Discard, Undo and the resume are the one piece of logic. The
/// model is made when the tab is first shown and reads the run again each time it is shown.
@MainActor @Observable
public final class RunChangesTabModel {
    public let runId: String
    public private(set) var review: ReviewModel?

    @ObservationIgnored private var lastEnded = -1
    @ObservationIgnored private var lastMarker: Int64?
    @ObservationIgnored private let client: (any ChangesClient)?
    @ObservationIgnored private let didChange: (@MainActor () -> Void)?

    /// - Parameter didChange: called after a decision, so the Runs list asks the daemon again.
    public init(
        runId: String, client: (any ChangesClient)?, didChange: (@MainActor () -> Void)? = nil
    ) {
        self.runId = runId
        self.client = client
        self.didChange = didChange
    }

    /// The number of files of a live change set, for the tab's label; 0 for any other.
    public var liveCount: Int {
        guard let review, review.isLive else { return 0 }
        return review.rows.count
    }

    /// The turns that ended are known: the live change set is read again when a turn has ended
    /// since the last call, and says which turn it is as of. Nothing is sent when the tab has not
    /// been opened.
    public func sync(endedTurns: [Int]) async {
        guard let review else { return }
        review.liveTurn = endedTurns.max()
        guard endedTurns.count != lastEnded else { return }
        lastEnded = endedTurns.count
        if review.isLive || review.summary == nil { await review.load() }
        review.liveTurn = endedTurns.max()
    }

    /// The daemon stored a live change set (`LiveChanges.liveMarker`): the set is read again when
    /// the marker is newer than the last one read. Nothing is sent when the tab has not been
    /// opened.
    public func sync(liveMarker: Int64?, endedTurns: [Int] = []) async {
        guard let review else { return }
        review.liveTurn = endedTurns.max()
        guard let liveMarker, liveMarker != lastMarker else { return }
        lastMarker = liveMarker
        if review.isLive || review.summary == nil { await review.load() }
        review.liveTurn = endedTurns.max()
    }

    /// The trace changed. Apply of the live set goes off while the newest turn
    /// runs (`working`), and the set is read again when the daemon stored a new listing.
    public func follow(endedTurns: [Int], liveMarker: Int64?, working: Bool) async {
        guard let review else { return }
        review.agentWorking = working
        await sync(liveMarker: liveMarker, endedTurns: endedTurns)
    }

    /// Why the tab has nothing to show, when it has no daemon to ask.
    public var unavailableText: String? { client == nil ? RunChangesTabText.notAvailable : nil }

    /// The tab is shown: make the model once, and read the run's change set.
    /// - Parameter endedTurns: the turns that have ended (`LiveChanges.endedTurns`), so the
    ///   reading made now counts as the one for them.
    public func show(endedTurns: [Int] = [], liveMarker: Int64? = nil) async {
        guard let client else { return }
        if review == nil {
            let made = ReviewModel(runId: runId, client: client)
            made.didChange = didChange
            review = made
        }
        await review?.load()
        // Opening the tab reads the set; the next turn end reads it again.
        review?.liveTurn = endedTurns.max()
        lastEnded = endedTurns.count
        lastMarker = liveMarker
    }
}
