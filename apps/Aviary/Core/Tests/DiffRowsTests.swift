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

    /// Finding F7: the diff helper sends each line with its ending; a row shows the line without
    /// it, so the view never draws an escaped newline.
    @Test func rowsDropTheLineEnding() {
        let hunk = DiffHunk(
            baseStart: 1, baseLines: 4, headStart: 0, headLines: 0,
            lines: [
                Self.line(.removed, "# a comment\n"), Self.line(.removed, "\n"),
                Self.line(.removed, "crlf\r\n"), Self.line(.removed, "last, no newline"),
            ])
        let rows = DiffRows.rows(for: hunk)
        #expect(rows.map(\.text) == ["# a comment", "", "crlf", "last, no newline"])
        #expect(rows.map { ReviewText.safe($0.text) }.allSatisfy { !$0.contains("\\u{") })
        // A carriage return inside the line is still made visible.
        #expect(DiffRows.text("a\rb\n") == "a\rb")
        #expect(ReviewText.safe(DiffRows.text("a\rb\n")) == "a\\u{D}b")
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
