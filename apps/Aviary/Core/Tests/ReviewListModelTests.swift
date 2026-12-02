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

    func changeSets(runId: String) async throws -> [ChangeSetSummary] {
        try lock.withLock {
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
    _ id: String, state: RunState = .completed, ended: EpochMicroseconds? = nil
) -> RunSummary {
    RunSummary(
        id: id, projectId: "proj-\(id)", agentId: "claude-code", state: state,
        startedAt: 1_000_000, endedAt: ended, cwd: "/p", profile: "standard")
}

private func summary(
    _ id: String, total: Int, state: ChangeSetState = .pending, created: EpochMicroseconds = 1
) -> ChangeSetSummary {
    ChangeSetSummary(
        changeSet: ChangeSet(
            id: id, runId: RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!, checkpointN: 1,
            state: state, createdAt: created),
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
        #expect(model.items.map(\.id) == ["b", "a"])
        #expect(model.items[0].state == .applied)
        #expect(model.items[0].countText == "1 change")
        #expect(model.items[1].countText == "3 changes")
        #expect(model.items[1].changeSetId == "csA")
        #expect(model.loaded)
    }

    @Test func emptyWhenNoRunHasChanges() async {
        let client = FakeListClient()
        let model = ReviewListModel(client: client)
        await model.refresh(runs: [run("a", ended: 2_000_000)])
        #expect(model.items.isEmpty)
        #expect(model.loaded)
    }

    @Test func skipsActiveRunsAndEmptySets() async {
        let client = FakeListClient()
        client.sets["live"] = [summary("cs1", total: 2)]
        client.sets["zero"] = [summary("cs2", total: 0)]
        let model = ReviewListModel(client: client)
        await model.refresh(runs: [run("live", state: .running), run("zero", ended: 1)])
        #expect(model.items.isEmpty)
        #expect(!client.asked.contains("live"))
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
        #expect(model.items.map(\.id) == ["b", "a"])
        #expect(model.items[0].state == .applied)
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
