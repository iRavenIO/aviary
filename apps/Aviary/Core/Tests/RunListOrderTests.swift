import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

private func item(
    _ id: String, agent: String = "claude-code", cwd: String = "/p", started: Int64,
    title: String? = nil, pinned: Bool? = nil
) -> RunSummary {
    RunSummary(
        id: id, projectId: "p", agentId: agent, state: .completed, startedAt: started, cwd: cwd,
        profile: "default", title: title, pinned: pinned)
}

@Suite struct RunListOrderTests {
    let runs = [
        item("a", agent: "codex", cwd: "/z", started: 1),
        item("b", cwd: "/m", started: 3, title: "Alpha"),
        item("c", cwd: "/a", started: 2, pinned: true),
        item("d", agent: "aider", cwd: "/b", started: 4, title: "zeta", pinned: true),
    ]

    private func ids(_ list: [RunSummary]) -> [String] { list.map(\.id) }

    @Test func dateOrder() {
        let s = RunListOrder.sections(runs, sort: .date, query: "")
        #expect(ids(s.pinned) == ["d", "c"])
        #expect(ids(s.others) == ["b", "a"])
    }

    @Test func nameOrderUsesTitleThenAgent() {
        let s = RunListOrder.sections(runs, sort: .name, query: "")
        #expect(ids(s.pinned) == ["c", "d"])  // claude-code, zeta
        #expect(ids(s.others) == ["b", "a"])  // Alpha, codex
    }

    @Test func pathOrder() {
        let s = RunListOrder.sections(runs, sort: .path, query: "")
        #expect(ids(s.pinned) == ["c", "d"])
        #expect(ids(s.others) == ["b", "a"])
    }

    @Test func pinnedOnTopInEveryOrder() {
        for sort in RunSort.allCases {
            let s = RunListOrder.sections(runs, sort: sort, query: "")
            #expect(Set(ids(s.pinned)) == ["c", "d"])
            #expect(s.others.allSatisfy { $0.pinned != true })
        }
    }

    @Test func queryFilters() {
        #expect(ids(RunListOrder.sections(runs, sort: .date, query: "ALPHA").others) == ["b"])
        #expect(ids(RunListOrder.sections(runs, sort: .date, query: "aider").pinned) == ["d"])
        #expect(ids(RunListOrder.sections(runs, sort: .date, query: "/z").others) == ["a"])
        #expect(RunListOrder.sections(runs, sort: .date, query: "nothing").others.isEmpty)
    }

    @Test func storedSort() {
        let defaults = UserDefaults(suiteName: "RunListOrderTests-\(UUID().uuidString)")!
        #expect(RunSort.stored(in: defaults) == .date)
        RunSort.path.store(in: defaults)
        #expect(RunSort.stored(in: defaults) == .path)
        defaults.set("bogus", forKey: RunSort.defaultsKey)
        #expect(RunSort.stored(in: defaults) == .date)
    }
}
