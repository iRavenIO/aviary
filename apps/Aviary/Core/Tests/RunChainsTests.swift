import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Chains of resumes in the run list (amendment C60).
@Suite struct RunChainsTests {
    private func resumed(
        _ id: String, _ state: RunState, started: Int64, of earlier: String?
    ) -> RunSummary {
        var summary = run(id, state, started: started)
        summary.resumeOf = earlier
        return summary
    }

    @Test func aChainOfThreeIsOneRowOfItsNewestRun() {
        let runs = [
            resumed("a", .interrupted, started: 10, of: nil),
            resumed("c", .running, started: 30, of: "b"),
            resumed("b", .interrupted, started: 20, of: "a"),
        ]
        let chains = RunChains.group(runs)
        #expect(chains.count == 1)
        #expect(chains[0].newest.id == "c")
        #expect(chains[0].newest.state == .running)
        #expect(chains[0].count == 3)
        #expect(chains[0].older.map(\.id) == ["b", "a"])
        #expect(RunChains.chain(containing: "a", in: runs)?.newest.id == "c")
    }

    @Test func twoChainsStaySeparateNewestFirst() {
        let runs = [
            resumed("a1", .interrupted, started: 10, of: nil),
            resumed("b1", .failed, started: 15, of: nil),
            resumed("a2", .completed, started: 20, of: "a1"),
            resumed("b2", .running, started: 40, of: "b1"),
        ]
        let chains = RunChains.group(runs)
        #expect(chains.map(\.newest.id) == ["b2", "a2"])
        #expect(chains.map(\.count) == [2, 2])
        #expect(chains[1].ids == ["a1", "a2"])
    }

    @Test func aRunWithNoResumeIsAChainOfOne() {
        let chains = RunChains.group([resumed("solo", .completed, started: 5, of: nil)])
        #expect(chains.map(\.newest.id) == ["solo"])
        #expect(chains[0].count == 1 && chains[0].older.isEmpty)
        #expect(RunChains.chain(containing: "other", in: []) == nil)
    }

    @Test func aMissingParentStartsItsOwnChain() {
        let runs = [
            resumed("x", .completed, started: 10, of: nil),
            resumed("y", .running, started: 20, of: "deleted"),
        ]
        let chains = RunChains.group(runs)
        #expect(chains.map(\.newest.id) == ["y", "x"])
        #expect(chains.allSatisfy { $0.count == 1 })
    }

    /// A cycle of `resumeOf` values must end and give one chain; so must a run that names
    /// itself.
    @Test func aCycleEndsAndGivesOneChain() {
        let runs = [
            resumed("p", .interrupted, started: 10, of: "r"),
            resumed("q", .interrupted, started: 20, of: "p"),
            resumed("r", .completed, started: 30, of: "q"),
            resumed("self", .failed, started: 5, of: "self"),
        ]
        let chains = RunChains.group(runs)
        #expect(chains.map(\.newest.id) == ["r", "self"])
        #expect(chains.map(\.count) == [3, 1])
    }

    @MainActor
    @Test func theModelListsOneRowPerChainAndFindsTheChainOfAnOlderRun() async {
        let client = FakeClient()
        client.runs = [
            resumed("r1", .interrupted, started: 10, of: nil),
            resumed("r2", .running, started: 20, of: "r1"),
            resumed("s1", .completed, started: 15, of: nil),
        ]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(model.visibleRuns.map(\.id) == ["r2", "s1"])
        #expect(model.chain(of: "r1")?.newest.id == "r2")
        // An older run opened from the run page stays selected and listed in the model.
        model.selectedRunID = "r1"
        #expect(model.selectedRun?.id == "r1")
        await model.shutdown()
    }
}
