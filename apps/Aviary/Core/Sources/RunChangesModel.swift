import AviaryKit
import Foundation
import Observation

/// What the Runs list shows beside the run state (spec 4.3, test UX-4): the change status, apart
/// from the state, with the two counts the chip text needs.
public struct RunChangeChip: Equatable, Sendable {
    public var status: RunChangeStatus
    /// Rows still waiting for a decision.
    public var toReview: Int
    /// Rows that were applied.
    public var applied: Int

    public static let none = RunChangeChip(status: .none, toReview: 0, applied: 0)

    public init(status: RunChangeStatus, toReview: Int, applied: Int) {
        self.status = status
        self.toReview = toReview
        self.applied = applied
    }

    /// The chip of a change set and its rows (ruling H24: the state comes from the rows).
    public static func make(rows: [ChangeRow]) -> RunChangeChip {
        let decisions = rows.map(\.change.decision)
        let status = ChangeSetState.runStatus(decisions: decisions)
        return RunChangeChip(
            status: status,
            toReview: decisions.filter { $0 == .pending || $0 == .held }.count,
            applied: decisions.filter { $0 == .applied }.count)
    }
}

/// The change chips of the Runs list. It asks the daemon about runs that have ended, keeps what it
/// learned, and asks again after a decision. It holds no view code.
@MainActor @Observable
public final class RunChangesModel {
    public private(set) var chips: [String: RunChangeChip] = [:]
    @ObservationIgnored private let client: (any ChangesClient)?

    public init(client: (any ChangesClient)?) { self.client = client }

    /// The chip of a run. A run that has not been asked about, or is still active, has none.
    public func chip(for run: RunSummary) -> RunChangeChip {
        chips[run.id] ?? .none
    }

    /// Forget a run's chip so the next `refresh` asks again.
    public func invalidate(_ runId: String) { chips[runId] = nil }

    /// Spec is silent: how many rows `changeSet` is asked for at most per run for the chip.
    private static let pageLimit = ChangeSetRequest.maxLimit

    /// Asks about every ended run whose chip is not final. Failures leave the chip as it was: the
    /// list must not break because the change calls do.
    public func refresh(runs: [RunSummary]) async {
        guard let client else { return }
        for run in runs where !Formatting.isActive(run.state) {
            if let known = chips[run.id], known.status != .pending, known.status != .partial {
                continue
            }
            guard let sets = try? await client.changeSets(runId: run.id) else { continue }
            guard let latest = sets.max(by: { $0.changeSet.createdAt < $1.changeSet.createdAt })
            else {
                chips[run.id] = RunChangeChip.none
                continue
            }
            var rows: [ChangeRow] = []
            var after: String?
            var complete = true
            for _ in 0..<100 {
                let request = ChangeSetRequest(
                    runId: run.id, changeSetId: latest.changeSet.id, after: after,
                    limit: Self.pageLimit)
                guard let page = try? await client.changeSet(request) else {
                    complete = false
                    break
                }
                rows += page.rows
                guard let next = page.nextAfter else { break }
                after = next
            }
            if complete { chips[run.id] = RunChangeChip.make(rows: rows) }
        }
    }
}
