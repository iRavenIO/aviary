import Testing

@testable import AviaryChanges

@Suite struct JournalClassifierTests {
    private let h1 = JournalFixture.hash(1)
    private let h2 = JournalFixture.hash(2)
    private let h3 = JournalFixture.hash(3)

    private func op(
        _ kind: JournalOperationKind, _ before: JournalPathState?, _ after: JournalPathState?,
        path: String = "p", seq: Int = 0
    ) -> JournalOperation {
        JournalOperation(seq: seq, op: kind, path: path, before: before, after: after)
    }

    @Test func table() {
        let f1 = JournalPathState.file(hash: h1, mode: 0o644)
        let f2 = JournalPathState.file(hash: h2, mode: 0o644)
        let f1x = JournalPathState.file(hash: h1, mode: 0o755)
        let rows: [(String, JournalOperation, PresentPathState, RecoveryClass)] = [
            // delete: file -> absent
            ("delete done", op(.delete, f1, nil), .absent, .done),
            ("delete not done", op(.delete, f1, nil), .file(hash: h1, mode: 0o644), .notDone),
            ("delete other content", op(.delete, f1, nil), .file(hash: h3, mode: 0o644), .foreign),
            ("delete other mode", op(.delete, f1, nil), .file(hash: h1, mode: 0o600), .foreign),
            ("delete now folder", op(.delete, f1, nil), .directory, .foreign),
            ("delete now symlink", op(.delete, f1, nil), .other, .foreign),
            // rmdir: folder -> absent
            ("rmdir done", op(.rmdir, .directory, nil), .absent, .done),
            ("rmdir not done", op(.rmdir, .directory, nil), .directory, .notDone),
            ("rmdir now file", op(.rmdir, .directory, nil), .file(hash: h1, mode: 0o644), .foreign),
            ("rmdir now symlink", op(.rmdir, .directory, nil), .other, .foreign),
            // mkdir: absent -> folder
            ("mkdir done", op(.mkdir, nil, .directory), .directory, .done),
            ("mkdir not done", op(.mkdir, nil, .directory), .absent, .notDone),
            ("mkdir now file", op(.mkdir, nil, .directory), .file(hash: h1, mode: 0o644), .foreign),
            ("mkdir now symlink", op(.mkdir, nil, .directory), .other, .foreign),
            // write over a file
            ("write done", op(.write, f1, f2), .file(hash: h2, mode: 0o644), .done),
            ("write not done", op(.write, f1, f2), .file(hash: h1, mode: 0o644), .notDone),
            ("write third content", op(.write, f1, f2), .file(hash: h3, mode: 0o644), .foreign),
            (
                "write after content, other mode", op(.write, f1, f2), .file(hash: h2, mode: 0o755),
                .foreign
            ),
            ("write setuid added", op(.write, f1, f2), .file(hash: h2, mode: 0o4644), .foreign),
            ("write file deleted", op(.write, f1, f2), .absent, .foreign),
            (
                "write upper-case hash", op(.write, f1, f2),
                .file(hash: h2.uppercased(), mode: 0o644), .done
            ),
            // write of a new file
            ("new done", op(.write, nil, f2), .file(hash: h2, mode: 0o644), .done),
            ("new not done", op(.write, nil, f2), .absent, .notDone),
            ("new taken by someone", op(.write, nil, f2), .file(hash: h3, mode: 0o644), .foreign),
            ("new now symlink", op(.write, nil, f2), .other, .foreign),
            // chmod
            ("chmod done", op(.chmod, f1, f1x), .file(hash: h1, mode: 0o755), .done),
            ("chmod not done", op(.chmod, f1, f1x), .file(hash: h1, mode: 0o644), .notDone),
            ("chmod content changed", op(.chmod, f1, f1x), .file(hash: h2, mode: 0o755), .foreign),
            ("chmod other mode", op(.chmod, f1, f1x), .file(hash: h1, mode: 0o700), .foreign),
            ("chmod deleted", op(.chmod, f1, f1x), .absent, .foreign),
        ]
        for (name, operation, present, expected) in rows {
            #expect(RecoveryClassifier.classify(operation, present: present) == expected, "\(name)")
        }
    }

    /// The marks do not enter: a whole plan is judged from the present states alone.
    @Test func wholePlan() {
        let plan = JournalFixture.mixedPlan()
        let present: [PresentPathState] = [
            .absent,  // delete done
            .directory,  // rmdir not done
            .other,  // mkdir: a symlink appeared
            .file(hash: JournalFixture.hash(2), mode: 0o644),  // write done
            .file(hash: JournalFixture.hash(3), mode: 0o644),  // write not done
            .file(hash: JournalFixture.hash(5), mode: 0o755),  // chmod done
        ]
        #expect(
            RecoveryClassifier.classify(plan: plan, present: present)
                == [.done, .notDone, .foreign, .done, .notDone, .done])
        // A missing present state is never read as done.
        #expect(
            RecoveryClassifier.classify(plan: plan, present: Array(present.prefix(2)))
                == [.done, .notDone, .foreign, .foreign, .foreign, .foreign])
    }

    /// A file replaced by a folder: delete then mkdir on one path (ruling H11).
    @Test func chainOnOnePath() {
        let f1 = JournalPathState.file(hash: h1, mode: 0o644)
        let plan = [
            op(.delete, f1, nil, path: "x", seq: 0),
            op(.mkdir, nil, .directory, path: "x", seq: 1),
            op(.write, nil, .file(hash: h2, mode: 0o644), path: "x/y", seq: 2),
        ]
        let y = PresentPathState.absent
        func run(_ x: PresentPathState) -> [RecoveryClass] {
            RecoveryClassifier.classify(plan: plan, present: [x, x, y])
        }
        #expect(run(.file(hash: h1, mode: 0o644)) == [.notDone, .notDone, .notDone])
        #expect(run(.absent) == [.done, .notDone, .notDone])
        #expect(run(.directory) == [.done, .done, .notDone])
        #expect(run(.other) == [.foreign, .foreign, .notDone])
        #expect(run(.file(hash: h3, mode: 0o644)) == [.foreign, .foreign, .notDone])
    }

    /// Review A-8: an NFC and an NFD name are two paths (SafeFS and SQLite compare bytes), so
    /// they must not be grouped into one chain. Grouped by `String` equality, the present state
    /// of the first would decide both.
    @Test func nfcAndNfdNamesAreTwoPaths() {
        let a = JournalPathState.file(hash: h1, mode: 0o644)
        let b = JournalPathState.file(hash: h2, mode: 0o644)
        let plan = [
            op(.write, nil, a, path: "caf\u{e9}", seq: 0),
            op(.write, a, b, path: "cafe\u{301}", seq: 1),
        ]
        let result = RecoveryClassifier.classify(
            plan: plan, present: [.absent, .file(hash: h2, mode: 0o644)])
        #expect(result == [.notDone, .done])
    }
}
