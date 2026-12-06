import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Answers `changeSets` per run from memory. The other change calls are never used by the list.
private final class FakeListClient: ChangesClient, @unchecked Sendable {
    private let lock = NSLock()
    var sets: [String: [ChangeSetSummary]] = [:]
    var failing: Set<String> = []
    private(set) var asked: [String] = []
    private(set) var inFlight = 0
    private(set) var maxInFlight = 0
    /// Calls for these runs wait until the run is released.
    var held: Set<String> = []
    private(set) var started: Set<String> = []

    func hasStarted(_ id: String) -> Bool { lock.withLock { started.contains(id) } }
    func release(_ id: String) { lock.withLock { _ = held.remove(id) } }

    func changeSets(runId: String) async throws -> [ChangeSetSummary] {
        lock.withLock {
            inFlight += 1
            maxInFlight = max(maxInFlight, inFlight)
            started.insert(runId)
        }
        while lock.withLock({ held.contains(runId) }) { await Task.yield() }
        // Let other calls start, so the bound on calls at once is exercised.
        for _ in 0..<5 { await Task.yield() }
        return try lock.withLock {
            inFlight -= 1
            asked.append(runId)
            if failing.contains(runId) { throw AviaryError(.invalidState, message: "down") }
            return sets[runId] ?? []
        }
    }
    func changeSet(_ request: ChangeSetRequest) async throws -> ChangeSetPage { fatalError() }
    func apply(_ request: ApplyChangesRequest) async throws -> ApplyResult { fatalError() }
    func discard(_ request: ChangeSetRef) async throws -> ChangeSetSummary { fatalError() }
    func undo(_ request: ApplyRef) async throws -> ApplyResult { fatalError() }
    func fileDiff(_ request: FileDiffRequest) async throws -> FileDiffReply { fatalError() }
    func resumeApply(_ request: ResumeApplyRequest) async throws -> ApplyResult { fatalError() }
}

private func run(
    _ id: String, state: RunState = .completed, ended: EpochMicroseconds? = nil,
    project: String? = nil
) -> RunSummary {
    RunSummary(
        id: id, projectId: project ?? "proj-\(id)", agentId: "claude-code", state: state,
        startedAt: 1_000_000, endedAt: ended, cwd: "/p", profile: "standard")
}

private func summary(
    _ id: String, total: Int, state: ChangeSetState = .pending, created: EpochMicroseconds = 1,
    stats: ChangeSetStats? = nil, checkpoint: Int = 1
) -> ChangeSetSummary {
    ChangeSetSummary(
        changeSet: ChangeSet(
            id: id, runId: RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!,
            checkpointN: checkpoint,
            state: state, stats: stats, createdAt: created),
        total: total)
}

@MainActor @Suite struct ReviewListModelTests {
    @Test func listsRunsWithChangesNewestFirst() async {
        let client = FakeListClient()
        client.sets["a"] = [summary("csA", total: 3)]
        client.sets["b"] = [summary("csB", total: 1, state: .applied)]
        client.sets["c"] = []
        let model = ReviewListModel(client: client)
        await model.refresh(runs: [
            run("a", ended: 2_000_000), run("b", ended: 5_000_000), run("c", ended: 9_000_000),
        ])
        // The open one first, then the decided one.
        #expect(model.items.map(\.id) == ["a", "b"])
        #expect(model.items[1].state == .applied)
        #expect(model.items[1].countText == "1 file")
        #expect(model.items[0].countText == "3 files")
        #expect(model.items[0].changeSetId == "csA")
        #expect(model.items[0].state.title == "Open")
        #expect(model.items[0].agentId == "claude-code")
        #expect(model.loaded)
        #expect(model.errorLine == nil)
    }

    @Test func emptyWhenNoRunHasChanges() async {
        let client = FakeListClient()
        let model = ReviewListModel(client: client)
        await model.refresh(runs: [run("a", ended: 2_000_000)])
        #expect(model.items.isEmpty)
        #expect(model.loaded)
    }

    @Test func skipsEmptySetsAndRunningRunsWithoutALiveSet() async {
        let client = FakeListClient()
        // A running run whose only set is not live, and one with an empty live set.
        client.sets["going"] = [summary("cs1", total: 2)]
        client.sets["empty"] = [summary("cs3", total: 0, checkpoint: 0)]
        client.sets["zero"] = [summary("cs2", total: 0)]
        let model = ReviewListModel(client: client)
        await model.refresh(runs: [
            run("going", state: .running), run("empty", state: .running), run("zero", ended: 1),
        ])
        #expect(model.items.isEmpty)
        #expect(model.live.isEmpty)
        #expect(model.errorLine == nil)
    }

    @Test func aRunningRunWithALiveSetIsListedLive() async {
        let client = FakeListClient()
        let stats = ChangeSetStats(addedLines: 4, removedLines: 1)
        client.sets["going"] = [summary("live1", total: 2, stats: stats, checkpoint: 0)]
        client.sets["done"] = [summary("cs2", total: 1)]
        let model = ReviewListModel(client: client)
        await model.refresh(runs: [run("going", state: .running), run("done", ended: 1)])
        #expect(model.live.map(\.id) == ["going"])
        #expect(model.live[0].isLive && model.live[0].changeSetId == "live1")
        #expect(model.live[0].liveText == "Changes so far")
        #expect(model.live[0].linesText == "+4 -1")
        // The live row is not among the sets waiting for a decision.
        #expect(model.items.map(\.id) == ["done"])
        #expect(model.groups.flatMap(\.items).allSatisfy { !$0.isLive })
        // Once the run ends, its live row leaves the Live group.
        client.sets["going"] = [summary("final", total: 2)]
        await model.refresh(runs: [run("going", ended: 9), run("done", ended: 1)])
        #expect(model.live.isEmpty)
        #expect(model.items.first?.changeSetId == "final")
    }

    @Test func aFailedCallKeepsTheLiveRowLive() async {
        let client = FakeListClient()
        client.sets["going"] = [summary("live1", total: 2, checkpoint: 0)]
        let model = ReviewListModel(client: client)
        await model.refresh(runs: [run("going", state: .running)])
        client.failing = ["going"]
        await model.refresh(runs: [run("going", state: .running)])
        #expect(model.live.map(\.id) == ["going"])
        #expect(model.errorLine == "Could not read the changes of 1 run.")
        // The run ended and its call failed: the live row is not kept as a final one.
        await model.refresh(runs: [run("going", ended: 5)])
        #expect(model.live.isEmpty && model.items.isEmpty)
    }

    @Test func liveTextNamesTheTurnWhenKnown() {
        let item = ReviewListItem(
            run: run("a", state: .running), changeSetId: "c", changeCount: 1, state: .pending,
            isLive: true, liveTurn: 3)
        #expect(item.liveText == "Changes so far (turn 3)")
        let final = ReviewListItem(run: run("b"), changeSetId: "c", changeCount: 1, state: .pending)
        #expect(final.liveText == nil)
    }

    @Test func usesTheNewestChangeSetOfARun() async {
        let client = FakeListClient()
        client.sets["a"] = [
            summary("old", total: 9, state: .discarded, created: 1),
            summary("new", total: 2, state: .partial, created: 5),
        ]
        let model = ReviewListModel(client: client)
        await model.refresh(runs: [run("a", ended: 3)])
        #expect(model.items.first?.changeSetId == "new")
        #expect(model.items.first?.state == .partial)
        #expect(model.items.first?.state.title == "Partly applied")
    }

    @Test func aFailedCallKeepsTheEarlierRow() async {
        let client = FakeListClient()
        client.sets["a"] = [summary("csA", total: 3)]
        client.sets["b"] = [summary("csB", total: 4)]
        let model = ReviewListModel(client: client)
        let runs = [run("a", ended: 2_000_000), run("b", ended: 3_000_000)]
        await model.refresh(runs: runs)
        client.failing = ["a"]
        client.sets["b"] = [summary("csB", total: 4, state: .applied)]
        await model.refresh(runs: runs)
        #expect(model.items.map(\.id) == ["a", "b"])
        #expect(model.items[1].state == .applied)
        #expect(model.errorLine == "Could not read the changes of 1 run.")
        // The next good refresh clears the line.
        client.failing = []
        await model.refresh(runs: runs)
        #expect(model.errorLine == nil)
    }

    @Test func aFailedFirstCallLeavesTheOtherRows() async {
        let client = FakeListClient()
        client.sets["b"] = [summary("csB", total: 4)]
        client.failing = ["a", "c"]
        let model = ReviewListModel(client: client)
        await model.refresh(runs: [run("a", ended: 1), run("b", ended: 2), run("c", ended: 3)])
        #expect(model.items.map(\.id) == ["b"])
        #expect(model.errorLine == "Could not read the changes of 2 runs.")
        #expect(model.loaded)
    }

    @Test func groupsByProjectOpenOnesFirst() async {
        let client = FakeListClient()
        client.sets["a1"] = [summary("c1", total: 1, state: .applied)]
        client.sets["a2"] = [summary("c2", total: 2, state: .pending)]
        client.sets["b1"] = [summary("c3", total: 3, state: .discarded)]
        client.sets["c1"] = [summary("c4", total: 4, state: .partial)]
        let model = ReviewListModel(client: client)
        await model.refresh(runs: [
            run("a1", ended: 9, project: "alpha"), run("a2", ended: 1, project: "alpha"),
            run("b1", ended: 50, project: "beta"), run("c1", ended: 5, project: "gamma"),
        ])
        let groups = model.groups
        // Projects with open rows first, newest first; beta has none open.
        // alpha's newest row (9) is newer than gamma's (5); beta is newest but decided.
        #expect(groups.map(\.project) == ["alpha", "gamma", "beta"])
        // Inside alpha the open row comes before the newer applied one.
        #expect(groups[0].items.map(\.id) == ["a2", "a1"])
        #expect(groups[0].openCount == 1)
        #expect(groups[1].items[0].state.title == "Partly applied")
    }

    @Test func linesComeFromTheStatsAndAreLeftOutWithout() async {
        let client = FakeListClient()
        let stats = ChangeSetStats(addedLines: 12, removedLines: 3)
        client.sets["a"] = [summary("c1", total: 2, stats: stats)]
        client.sets["b"] = [summary("c2", total: 1)]
        let model = ReviewListModel(client: client)
        await model.refresh(runs: [run("a", ended: 2), run("b", ended: 1)])
        #expect(model.items.first { $0.id == "a" }?.linesText == "+12 -3")
        #expect(model.items.first { $0.id == "b" }?.linesText == nil)
    }

    @Test func asksAboutTheNewestHundredRunsFourAtATime() async {
        let client = FakeListClient()
        let runs = (0..<130).map { run("r\($0)", ended: EpochMicroseconds($0 + 1)) }
        for r in runs { client.sets[r.id] = [summary("cs-\(r.id)", total: 1)] }
        let model = ReviewListModel(client: client)
        await model.refresh(runs: runs)
        #expect(client.asked.count == 100)
        #expect(!client.asked.contains("r0"))
        #expect(client.asked.contains("r129"))
        #expect(client.maxInFlight <= 4)
        #expect(model.items.count == 100)
    }

    @Test func aNewerRefreshWins() async {
        let client = FakeListClient()
        client.sets["old"] = [summary("c1", total: 1)]
        client.sets["new"] = [summary("c2", total: 1)]
        client.held = ["old"]
        let model = ReviewListModel(client: client)
        let first = Task { await model.refresh(runs: [run("old", ended: 1)]) }
        while !client.hasStarted("old") { await Task.yield() }
        await model.refresh(runs: [run("new", ended: 2)])
        client.release("old")
        await first.value
        // The older refresh ends last, but the list is that of the refresh started last.
        #expect(model.items.map(\.id) == ["new"])
    }

    @Test func tieBreaksByRunId() async {
        let client = FakeListClient()
        client.sets["x"] = [summary("c1", total: 1)]
        client.sets["y"] = [summary("c2", total: 1)]
        let model = ReviewListModel(client: client)
        await model.refresh(runs: [run("y", ended: 7), run("x", ended: 7)])
        #expect(model.items.map(\.id) == ["x", "y"])
    }

    @Test func withoutAClientTheListIsEmptyAndLoaded() async {
        let model = ReviewListModel(client: nil)
        await model.refresh(runs: [run("a", ended: 1)])
        #expect(model.items.isEmpty)
        #expect(model.loaded)
    }
}
