import AviaryKit
import Foundation
import Observation

/// The state of a change set as the Review page words it.
// Spec is silent: the plan names "pending, applied, undone, discarded", but the daemon's change
// set has no undone state (an Undo returns rows to pending, ruling H24), and a part-applied set
// has its own state. So the page shows the four states the daemon reports. Premium plan C4 words
// a pending set "Open", as a merge request is.
public enum ReviewListState: String, Sendable, Equatable, CaseIterable {
    case pending, partial, applied, discarded
    /// The run was resumed and its undecided changes went on in the new run: shown, not open.
    case carried

    /// The state of a set as the daemon sent it: a carried set is `carried` whatever its rows.
    public init(_ summary: ChangeSetSummary) {
        self = summary.carriedInto != nil ? .carried : ReviewListState(summary.changeSet.state)
    }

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
        case .pending: "Open"
        case .partial: "Partly applied"
        case .applied: "Applied"
        case .discarded: "Discarded"
        case .carried: "Carried"
        }
    }

    /// A set that still waits for a decision.
    public var isOpen: Bool { self == .pending || self == .partial }
}

/// One row of the Review page, a merge request: a run and its newest change set.
public struct ReviewListItem: Equatable, Sendable, Identifiable {
    public var run: RunSummary
    public var changeSetId: String
    /// The number of rows in the set: one per changed file.
    public var changeCount: Int
    public var state: ReviewListState
    /// Lines added and removed, when the daemon counted them; nil when the set lacks them.
    public var addedLines: Int?
    public var removedLines: Int?
    /// The apply Undo would reverse, while the daemon names one (C64): the row keeps Undo.
    public var undoableApplyId: String?
    /// The set is the live one of a run that is still going (C64, point 15). It can be applied
    /// at the end of a turn (C68), in the Review window or the run's Changes tab.
    public var isLive: Bool
    /// The turn whose end the live set is as of, when known.
    public var liveTurn: Int?

    public var id: String { run.id }
    public var runId: String { run.id }
    public var agentId: String { run.agentId }
    public var projectName: String { run.projectId }
    /// The name the person gave the run, if any.
    public var title: String? { run.title }
    public var fileCount: Int { changeCount }
    /// When the run ended, else when it started.
    public var endedAt: Date? {
        (run.endedAt ?? run.startedAt).map(Formatting.date(from:))
    }

    public init(
        run: RunSummary, changeSetId: String, changeCount: Int, state: ReviewListState,
        addedLines: Int? = nil, removedLines: Int? = nil, undoableApplyId: String? = nil,
        isLive: Bool = false, liveTurn: Int? = nil
    ) {
        self.isLive = isLive
        self.liveTurn = liveTurn
        self.undoableApplyId = undoableApplyId
        self.run = run
        self.changeSetId = changeSetId
        self.changeCount = changeCount
        self.state = state
        self.addedLines = addedLines
        self.removedLines = removedLines
    }

    /// "1 file" or "N files".
    public var countText: String { changeCount == 1 ? "1 file" : "\(changeCount) files" }

    /// "Changes so far (turn 3)" for a live set, "Changes so far" when its turn is not known,
    /// nil for any other set.
    public var liveText: String? {
        guard isLive else { return nil }
        return "Changes so far" + (liveTurn.map { " (turn \($0))" } ?? "")
    }

    /// "+12 -3", or nil when the set has no line counts.
    public var linesText: String? {
        guard addedLines != nil || removedLines != nil else { return nil }
        return "+\(addedLines ?? 0) -\(removedLines ?? 0)"
    }
}

/// The rows of one project on the Review page.
public struct ReviewListGroup: Equatable, Sendable, Identifiable {
    public var project: String
    public var items: [ReviewListItem]
    public var id: String { project }
    public var openCount: Int { items.filter { $0.state.isOpen }.count }
}

/// The runs that have a change set, as merge requests grouped by project. It asks the daemon
/// through the change calls it already has and holds no view code.
@MainActor @Observable
public final class ReviewListModel {
    /// The newest runs asked about on a refresh.
    public nonisolated static let maxRuns = 100
    /// At most this many `changeSets` calls run at once.
    public nonisolated static let maxConcurrentCalls = 4

    public private(set) var items: [ReviewListItem]
    /// The runs still going that have a live set with changes (C64, point 15), newest first.
    /// They are not in `items`, so they count in no total of sets waiting for a decision.
    public private(set) var live: [ReviewListItem] = []
    /// True after the first `refresh` has finished.
    public private(set) var loaded: Bool
    /// One line when calls failed on the last refresh, else nil.
    public private(set) var errorLine: String?
    @ObservationIgnored private let client: (any ChangesClient)?
    @ObservationIgnored private var generation = 0

    public init(
        client: (any ChangesClient)?, items: [ReviewListItem] = [], live: [ReviewListItem] = [],
        loaded: Bool = false
    ) {
        self.client = client
        self.items = Self.ordered(items)
        self.live = live
        self.loaded = loaded
    }

    /// The rows grouped by project: projects with open rows first, then the project with the
    /// newest row, then by name. Inside a group open rows come first, then the newest.
    public var groups: [ReviewListGroup] { Self.grouped(items) }

    /// Asks about the newest ended runs, and the runs still going for their live set. A run
    /// whose call fails keeps the row it had; the page must not break because one call does. A
    /// refresh started later wins over this one.
    public func refresh(runs: [RunSummary]) async {
        guard let client else {
            loaded = true
            return
        }
        generation &+= 1
        let mine = generation
        let newest = runs.sorted {
            Self.time($0) != Self.time($1) ? Self.time($0) > Self.time($1) : $0.id < $1.id
        }
        let ended = newest.filter { !Formatting.isActive($0.state) }.prefix(Self.maxRuns)
        let going = newest.filter { Formatting.isActive($0.state) }.prefix(Self.maxRuns)
        let answers = await Self.ask(client, Array(ended) + Array(going))
        guard mine == generation else { return }
        let before = Dictionary(
            (items + live).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var found: [ReviewListItem] = []
        var failed = 0
        for run in ended {
            switch answers[run.id] {
            case .some(.success(let sets)):
                guard
                    let latest = sets.max(by: { $0.changeSet.createdAt < $1.changeSet.createdAt }),
                    latest.total > 0
                else { continue }
                found.append(
                    ReviewListItem(
                        run: run, changeSetId: latest.changeSet.id, changeCount: latest.total,
                        state: ReviewListState(latest),
                        addedLines: latest.changeSet.stats?.addedLines,
                        removedLines: latest.changeSet.stats?.removedLines,
                        undoableApplyId: latest.undoableApplyId))
            case .some(.failure), .none:
                failed += 1
                if let old = before[run.id], !old.isLive { found.append(old) }
            }
        }
        var liveFound: [ReviewListItem] = []
        for run in going {
            switch answers[run.id] {
            case .some(.success(let sets)):
                guard
                    let set = sets.filter(\.changeSet.isLive)
                        .max(by: { $0.changeSet.createdAt < $1.changeSet.createdAt }),
                    set.total > 0
                else { continue }
                liveFound.append(
                    ReviewListItem(
                        run: run, changeSetId: set.changeSet.id, changeCount: set.total,
                        state: ReviewListState(set.changeSet.state),
                        addedLines: set.changeSet.stats?.addedLines,
                        removedLines: set.changeSet.stats?.removedLines,
                        isLive: true, liveTurn: before[run.id]?.liveTurn))
            case .some(.failure), .none:
                failed += 1
                if let old = before[run.id], old.isLive { liveFound.append(old) }
            }
        }
        items = Self.ordered(found)
        live = liveFound
        errorLine =
            failed == 0
            ? nil
            : "Could not read the changes of \(failed == 1 ? "1 run" : "\(failed) runs")."
        loaded = true
    }

    private enum Answer: Sendable {
        case success([ChangeSetSummary])
        case failure
    }

    /// One call per run, at most `maxConcurrentCalls` at a time.
    private nonisolated static func ask(
        _ client: any ChangesClient, _ runs: [RunSummary]
    ) async -> [String: Answer] {
        await withTaskGroup(of: (String, Answer).self) { group in
            var answers: [String: Answer] = [:]
            var next = 0
            func start() {
                let id = runs[next].id
                next += 1
                group.addTask {
                    do { return (id, .success(try await client.changeSets(runId: id))) } catch {
                        return (id, .failure)
                    }
                }
            }
            while next < runs.count && next < maxConcurrentCalls { start() }
            while let (id, answer) = await group.next() {
                answers[id] = answer
                if next < runs.count { start() }
            }
            return answers
        }
    }

    private static func time(_ run: RunSummary) -> EpochMicroseconds {
        run.endedAt ?? run.startedAt ?? 0
    }

    /// Open rows first, then the newest end time; a tie is broken by run id so the order is
    /// stable.
    static func ordered(_ items: [ReviewListItem]) -> [ReviewListItem] {
        items.sorted { a, b in
            if a.state.isOpen != b.state.isOpen { return a.state.isOpen }
            let ta = time(a.run)
            let tb = time(b.run)
            return ta != tb ? ta > tb : a.id < b.id
        }
    }

    static func grouped(_ items: [ReviewListItem]) -> [ReviewListGroup] {
        var byProject: [String: [ReviewListItem]] = [:]
        for item in items { byProject[item.projectName, default: []].append(item) }
        let groups = byProject.map { ReviewListGroup(project: $0.key, items: ordered($0.value)) }
        return groups.sorted { a, b in
            let aOpen = a.openCount > 0
            let bOpen = b.openCount > 0
            if aOpen != bOpen { return aOpen }
            let ta = a.items.map { time($0.run) }.max() ?? 0
            let tb = b.items.map { time($0.run) }.max() ?? 0
            return ta != tb ? ta > tb : a.project < b.project
        }
    }
}
