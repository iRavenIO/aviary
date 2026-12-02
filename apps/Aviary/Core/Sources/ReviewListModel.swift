import AviaryKit
import Foundation
import Observation

/// The state of a change set as the Review page words it.
// Spec is silent: the plan names "pending, applied, undone, discarded", but the daemon's change
// set has no undone state (an Undo returns rows to pending, ruling H24), and a part-applied set
// has its own state. So the page shows the four states the daemon reports.
public enum ReviewListState: String, Sendable, Equatable, CaseIterable {
    case pending, partial, applied, discarded

    public init(_ state: ChangeSetState) {
        switch state {
        case .pending: self = .pending
        case .partial: self = .partial
        case .applied: self = .applied
        case .discarded: self = .discarded
        }
    }

    public var title: String {
        switch self {
        case .pending: "Pending"
        case .partial: "Partly applied"
        case .applied: "Applied"
        case .discarded: "Discarded"
        }
    }
}

/// One row of the Review page: a run and its newest change set.
public struct ReviewListItem: Equatable, Sendable, Identifiable {
    public var run: RunSummary
    public var changeSetId: String
    /// The number of changes in the set.
    public var changeCount: Int
    public var state: ReviewListState

    public var id: String { run.id }
    public var projectName: String { run.projectId }
    /// When the run ended, else when it started.
    public var endedAt: Date? {
        (run.endedAt ?? run.startedAt).map(Formatting.date(from:))
    }

    public init(run: RunSummary, changeSetId: String, changeCount: Int, state: ReviewListState) {
        self.run = run
        self.changeSetId = changeSetId
        self.changeCount = changeCount
        self.state = state
    }

    /// "1 change" or "N changes".
    public var countText: String { changeCount == 1 ? "1 change" : "\(changeCount) changes" }
}

/// The runs that have a change set, newest first. It asks the daemon through the change calls it
/// already has and holds no view code.
@MainActor @Observable
public final class ReviewListModel {
    public private(set) var items: [ReviewListItem]
    /// True after the first `refresh` has finished.
    public private(set) var loaded: Bool
    @ObservationIgnored private let client: (any ChangesClient)?

    public init(
        client: (any ChangesClient)?, items: [ReviewListItem] = [], loaded: Bool = false
    ) {
        self.client = client
        self.items = items
        self.loaded = loaded
    }

    /// Asks about every run that has ended. A run whose call fails keeps the row it had; the page
    /// must not break because one call does.
    public func refresh(runs: [RunSummary]) async {
        guard let client else {
            loaded = true
            return
        }
        let before = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var found: [ReviewListItem] = []
        for run in runs where !Formatting.isActive(run.state) {
            do {
                let sets = try await client.changeSets(runId: run.id)
                guard
                    let latest = sets.max(by: { $0.changeSet.createdAt < $1.changeSet.createdAt }),
                    latest.total > 0
                else { continue }
                found.append(
                    ReviewListItem(
                        run: run, changeSetId: latest.changeSet.id, changeCount: latest.total,
                        state: ReviewListState(latest.changeSet.state)))
            } catch {
                if let old = before[run.id] { found.append(old) }
            }
        }
        items = Self.newestFirst(found)
        loaded = true
    }

    /// Newest end time first; a tie is broken by run id so the order is stable.
    static func newestFirst(_ items: [ReviewListItem]) -> [ReviewListItem] {
        items.sorted { a, b in
            let ta = a.run.endedAt ?? a.run.startedAt ?? 0
            let tb = b.run.endedAt ?? b.run.startedAt ?? 0
            return ta != tb ? ta > tb : a.id < b.id
        }
    }
}
