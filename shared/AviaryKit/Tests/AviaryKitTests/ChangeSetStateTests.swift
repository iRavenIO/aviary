import Testing

@testable import AviaryKit

@Suite struct ChangeSetStateTests {
    private typealias D = ChangeDecision

    @Test func deriveTable() {
        let table: [([D], ChangeSetState)] = [
            ([.pending], .pending),
            ([.pending, .pending, .skipped], .pending),
            ([.pending, .discarded], .pending),
            ([.pending, .applied], .partial),
            ([.held, .applied, .skipped], .partial),
            ([.applied], .applied),
            ([.applied, .skipped, .discarded], .applied),
            ([.discarded, .discarded], .discarded),
            ([.skipped], .discarded),
            ([.skipped, .discarded], .discarded),
        ]
        for (decisions, expected) in table {
            #expect(ChangeSetState.derive(decisions: decisions) == expected, "\(decisions)")
        }
    }

    @Test func undoMakesOneRowPendingAgain() {
        #expect(ChangeSetState.derive(decisions: [D.applied, .applied]) == .applied)
        #expect(ChangeSetState.derive(decisions: [D.applied, .pending]) == .partial)
        #expect(ChangeSetState.derive(decisions: [D.pending, .pending]) == .pending)
    }

    @Test func runStatusFollowsTheState() {
        #expect(ChangeSetState.runStatus(decisions: [D]()) == .none)
        #expect(ChangeSetState.runStatus(decisions: [D.pending]) == .pending)
        #expect(ChangeSetState.runStatus(decisions: [D.pending, .applied]) == .partial)
        #expect(ChangeSetState.runStatus(decisions: [D.applied]) == .applied)
        #expect(ChangeSetState.runStatus(decisions: [D.discarded]) == .discarded)
    }

    @Test func statsCountKindsAndFlags() {
        let changes = [
            Change(changesetId: "c", path: "a", kind: .added, flags: [.large, .binary]),
            Change(changesetId: "c", path: "b", kind: .added, flags: [.ignored]),
            Change(changesetId: "c", path: "d", kind: .renamed, oldPath: "e"),
            Change(changesetId: "c", path: "f", kind: .deleted),
        ]
        let stats = ChangeSetStats(counting: changes, addedLines: 3)
        #expect(stats.added == 2 && stats.renamed == 1 && stats.deleted == 1)
        #expect(stats.flagged == 1 && stats.ignored == 1 && stats.total == 4)
        #expect(stats.addedLines == 3 && stats.removedLines == nil)
    }
}
