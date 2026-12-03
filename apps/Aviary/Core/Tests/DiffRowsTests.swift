import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@Suite struct DiffRowsTests {
    private static func line(_ op: DiffLineOp, _ text: String) -> DiffLine {
        DiffLine(op: op, text: text)
    }

    private static let first = DiffHunk(
        baseStart: 10, baseLines: 3, headStart: 10, headLines: 3,
        lines: [
            line(.context, "a"), line(.removed, "b"), line(.added, "B"), line(.added, "B2"),
            line(.context, "c"),
        ])
    private static let second = DiffHunk(
        baseStart: 40, baseLines: 2, headStart: 41, headLines: 1,
        lines: [line(.removed, "x"), line(.removed, "y"), line(.added, "z")])

    @Test func numbersFollowEachHunksStart() {
        let one = DiffRows.rows(for: Self.first)
        #expect(one.map(\.oldNumber) == [10, 11, nil, nil, 12])
        #expect(one.map(\.newNumber) == [10, nil, 11, 12, 13])
        let two = DiffRows.rows(for: Self.second)
        #expect(two.map(\.oldNumber) == [40, 41, nil])
        #expect(two.map(\.newNumber) == [nil, nil, 41])
        #expect(two.map(\.text) == ["x", "y", "z"])
    }

    @Test func anEmptySideCountsFromOne() {
        let hunk = DiffHunk(
            baseStart: 0, baseLines: 0, headStart: 1, headLines: 2,
            lines: [Self.line(.added, "p"), Self.line(.added, "q")])
        #expect(DiffRows.rows(for: hunk).map(\.newNumber) == [1, 2])
    }

    @Test func countsAddedAndRemoved() {
        let counts = DiffRows.counts([Self.first, Self.second])
        #expect(counts.added == 3 && counts.removed == 3)
        #expect(DiffRows.counts([]) == (0, 0))
    }

    @Test func badgesMapTheKinds() {
        #expect(DiffBadge(kind: .added) == .added && DiffBadge(kind: .deleted) == .deleted)
        #expect(DiffBadge(kind: .renamed) == .renamed)
        for kind in [ChangeKind.modified, .modeChanged, .typeChanged] {
            #expect(DiffBadge(kind: kind) == .changed)
        }
    }
}
