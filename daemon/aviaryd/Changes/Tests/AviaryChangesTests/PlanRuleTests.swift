import AviaryKit
import Foundation
import Testing

@testable import AviaryChanges

/// AI-1 and AI-2, planning part: the rule of H17 and the resolutions of H18.
@Suite struct PlanRuleTests {
    typealias F = PlanFixture

    struct Case: CustomStringConvertible, Sendable {
        var base: PlanPathState
        var agent: PlanPathState
        var current: PlanPathState
        var description: String { "B=\(base) A=\(agent) Y=\(current)" }
    }

    /// Every B and A the change set can hold for one path, against every Y that matters: absent,
    /// B, A, another hash, and the same hash with another mode.
    static let cases: [Case] = {
        let bs: [PlanPathState] = [.absent, F.file(F.h1)]
        let agents: [PlanPathState] = [
            .absent, F.file(F.h2), F.file(F.h1, 0o755), F.file(F.h2, 0o755),
        ]
        let ys: [PlanPathState] = [
            .absent, F.file(F.h1), F.file(F.h1, 0o755), F.file(F.h2), F.file(F.h2, 0o755),
            F.file(F.h3),
        ]
        var out: [Case] = []
        for b in bs {
            for a in agents where a != b && !(b == .absent && a == .absent) {
                if b == .absent, case .file(_, let m) = a, m != 0o644 { continue }
                for y in ys { out.append(Case(base: b, agent: a, current: y)) }
            }
        }
        return out
    }()

    static func kind(_ b: PlanPathState, _ a: PlanPathState) -> ChangeKind {
        switch (b, a) {
        case (.absent, _): return .added
        case (_, .absent): return .deleted
        case (.file(let hb, _), .file(let ha, _)) where hb == ha: return .modeChanged
        default: return .modified
        }
    }

    // AI-1 (clean rows) and AI-2 (conflicts): the H17 table.
    @Test("AI-1 and AI-2: H17 verdict and operations", arguments: cases)
    func h17Table(_ c: Case) {
        let change = PlanChange(
            path: "src/f.txt", kind: Self.kind(c.base, c.agent), base: c.base, agent: c.agent)
        var files: [String: PlanPathState] = ["src/other": F.file(F.h3)]
        if c.current != .absent { files["src/f.txt"] = c.current }
        let plan = F.plan([change], files: files)
        let file = plan.files[0]
        if c.current == c.agent {
            #expect(file.verdict == .alreadyEqual)
            #expect(file.outcome == .markApplied)
            #expect(file.decision == .applied)
            #expect(plan.operations.isEmpty)
        } else if c.current == c.base {
            #expect(file.verdict == .clean)
            #expect(file.outcome == .write)
            #expect(plan.operations.count == 1)
            let op = plan.operations[0]
            #expect(op.path == "src/f.txt")
            #expect(op.before == F.journal(c.base))
            #expect(op.after == F.journal(c.agent))
            switch Self.kind(c.base, c.agent) {
            case .added, .modified: #expect(op.op == .write)
            case .deleted: #expect(op.op == .delete)
            default: #expect(op.op == .chmod)
            }
            #expect((op.tempName != nil) == (op.op != .chmod))
        } else {
            #expect(file.verdict == .conflict)
            #expect(file.outcome == .unresolved)
            #expect(file.decision == nil)
            #expect(plan.operations.isEmpty)
        }
    }

    @Test("AI-1: a clean add creates missing folders, parents first")
    func cleanAddCreatesFolders() {
        let plan = F.plan([F.added("a/b/c/new.txt")], files: ["keep.txt": F.file(F.h3)])
        #expect(F.ops(plan) == ["mkdir a", "mkdir a/b", "mkdir a/b/c", "write a/b/c/new.txt"])
        #expect(plan.files[0].operations == [3])
    }

    // MARK: Resolutions (AI-2)

    @Test("AI-2: Keep mine writes nothing and skips the row")
    func keepMine() {
        let plan = F.plan(
            [F.modified("f.txt")], files: ["f.txt": F.file(F.h3)], resolutions: ["f.txt": .keepMine]
        )
        #expect(plan.files[0].verdict == .conflict)
        #expect(plan.files[0].outcome == .skipped)
        #expect(plan.files[0].decision == .skipped)
        #expect(plan.operations.isEmpty)
    }

    @Test("AI-2: Take agent's replaces Y and records Y as before")
    func takeAgentsReplaces() {
        let plan = F.plan(
            [F.modified("f.txt")], files: ["f.txt": F.file(F.h3, 0o600)],
            resolutions: ["f.txt": .takeAgents])
        #expect(plan.files[0].outcome == .write)
        #expect(plan.files[0].resolution == .takeAgents)
        #expect(plan.operations.count == 1)
        #expect(plan.operations[0].op == .write)
        #expect(plan.operations[0].before == .file(hash: F.h3, mode: 0o600))
        #expect(plan.operations[0].after == .file(hash: F.h2, mode: 0o644))
    }

    @Test("AI-2: Take agent's deletes Y when A is absent")
    func takeAgentsDeletes() {
        let plan = F.plan(
            [F.deleted("f.txt")], files: ["f.txt": F.file(F.h3)],
            resolutions: ["f.txt": .takeAgents])
        #expect(F.ops(plan) == ["delete f.txt"])
        #expect(plan.operations[0].before == .file(hash: F.h3, mode: 0o644))
        #expect(plan.operations[0].after == nil)
    }

    @Test("AI-2: Take agent's writes A when the person deleted the file")
    func takeAgentsWhereYAbsent() {
        let plan = F.plan(
            [F.modified("d/f.txt")], files: ["x": F.file(F.h3)],
            resolutions: ["d/f.txt": .takeAgents])
        #expect(F.ops(plan) == ["mkdir d", "write d/f.txt"])
        #expect(plan.operations[1].before == nil)
    }

    @Test("AI-2: Take agent's on equal content with another mode is a mode change")
    func takeAgentsChmod() {
        let plan = F.plan(
            [F.modified("f.txt")], files: ["f.txt": F.file(F.h2, 0o755)],
            resolutions: ["f.txt": .takeAgents])
        #expect(F.ops(plan) == ["chmod f.txt"])
    }

    @Test("AI-2: Keep both writes A beside Y as name.aviary.ext")
    func keepBoth() {
        let plan = F.plan(
            [F.modified("src/main.swift")], files: ["src/main.swift": F.file(F.h3)],
            resolutions: ["src/main.swift": .keepBoth])
        let file = plan.files[0]
        #expect(file.outcome == .write)
        #expect(file.keptBothPath == "src/main.aviary.swift")
        #expect(F.ops(plan) == ["write src/main.aviary.swift"])
        #expect(plan.operations[0].before == nil)
        #expect(plan.operations[0].after == .file(hash: F.h2, mode: 0o644))
    }

    @Test("AI-2: Keep both is not offered when A or Y is absent")
    func keepBothNotOffered() {
        let noA = F.plan(
            [F.deleted("f.txt")], files: ["f.txt": F.file(F.h3)], resolutions: ["f.txt": .keepBoth])
        #expect(noA.files[0].outcome == .keepBothNotOffered)
        #expect(noA.files[0].verdict == .conflict)
        #expect(noA.operations.isEmpty)
        let noY = F.plan(
            [F.modified("f.txt")], files: ["x": F.file(F.h3)], resolutions: ["f.txt": .keepBoth])
        #expect(noY.files[0].outcome == .keepBothNotOffered)
        #expect(noY.operations.isEmpty)
    }

    @Test("AI-2: a resolution on a clean row is ignored; a conflict without one writes nothing")
    func resolutionScope() {
        let plan = F.plan(
            [F.modified("a.txt"), F.modified("b.txt")],
            files: ["a.txt": F.file(F.h1), "b.txt": F.file(F.h3)],
            resolutions: ["a.txt": .keepMine])
        #expect(plan.files[0].outcome == .write)
        #expect(plan.files[0].resolution == nil)
        #expect(plan.files[1].outcome == .unresolved)
        #expect(F.ops(plan) == ["write a.txt"])
    }

    @Test(
        "AI-2: Keep both name forms",
        arguments: [
            ("main.swift", 1, "main.aviary.swift"), ("a.tar.gz", 1, "a.tar.aviary.gz"),
            (".bashrc", 1, ".bashrc.aviary"), ("Makefile", 1, "Makefile.aviary"),
            ("x.", 1, "x..aviary"), ("main.swift", 2, "main.aviary-2.swift"),
            ("Makefile", 99, "Makefile.aviary-99"),
        ])
    func keepBothNames(_ name: String, _ n: Int, _ expected: String) {
        #expect(ApplyPlanner.keepBothName(name, number: n) == expected)
    }

    @Test("AI-2: Keep both skips names taken in the folder, in any case or Unicode form")
    func keepBothTakenNames() {
        // "é" as NFD in the listing, NFC in the path.
        let files: [String: PlanPathState] = [
            "d/caf\u{E9}.txt": F.file(F.h3), "d/CAFE\u{301}.AVIARY.txt": F.file(F.h1),
            "d/caf\u{E9}.aviary-2.TXT": F.file(F.h1),
        ]
        let plan = F.plan(
            [F.modified("d/caf\u{E9}.txt")], files: files,
            resolutions: ["d/caf\u{E9}.txt": .keepBoth])
        #expect(plan.files[0].keptBothPath == "d/caf\u{E9}.aviary-3.txt")
    }

    @Test("AI-2: Keep both skips the plan's own targets")
    func keepBothAvoidsOwnTargets() {
        let plan = F.plan(
            [F.modified("a.txt"), F.added("a.aviary.txt")], files: ["a.txt": F.file(F.h3)],
            resolutions: ["a.txt": .keepBoth])
        #expect(plan.files.first { $0.path == "a.txt" }?.keptBothPath == "a.aviary-2.txt")
        #expect(F.ops(plan) == ["write a.aviary-2.txt", "write a.aviary.txt"])
    }

    @Test("AI-2: Keep both takes -99 when 1 to 98 are taken and fails when all 99 are")
    func keepBothLimit() {
        var files: [String: PlanPathState] = ["a.txt": F.file(F.h3)]
        for n in 1...98 { files[ApplyPlanner.keepBothName("a.txt", number: n)] = F.file(F.h1) }
        let last = F.plan([F.modified("a.txt")], files: files, resolutions: ["a.txt": .keepBoth])
        #expect(last.files[0].keptBothPath == "a.aviary-99.txt")
        files["a.aviary-99.txt"] = F.file(F.h1)
        let none = F.plan([F.modified("a.txt")], files: files, resolutions: ["a.txt": .keepBoth])
        #expect(none.files[0].outcome == .keepBothNoFreeName)
        #expect(none.files[0].decision == nil)
        #expect(none.operations.isEmpty)
    }

    @Test("AI-2: Keep both fails when every candidate is over 255 bytes")
    func keepBothTooLong() {
        let name = String(repeating: "n", count: 250) + ".txt"
        let plan = F.plan(
            [F.modified(name)], files: [name: F.file(F.h3)], resolutions: [name: .keepBoth])
        #expect(plan.files[0].outcome == .keepBothNoFreeName)
        #expect(plan.operations.isEmpty)
    }

    // MARK: Renames (H11)

    @Test("AI-1: a rename is a delete of the old path and a write of the new one")
    func rename() {
        let plan = F.plan([F.renamed("old/a.txt", "new/a.txt")], files: ["old/a.txt": F.file(F.h1)])
        #expect(F.ops(plan) == ["delete old/a.txt", "rmdir old", "mkdir new", "write new/a.txt"])
        #expect(plan.files[0].verdict == .clean)
        #expect(plan.files[0].operations == [0, 3])
    }

    @Test("AI-1: a rename keeps a folder that the checkpoint still has")
    func renameKeepsCheckpointFolder() {
        let plan = F.plan(
            [F.renamed("old/a.txt", "new/a.txt")], files: ["old/a.txt": F.file(F.h1)],
            checkpointFolders: ["old"])
        #expect(F.ops(plan) == ["delete old/a.txt", "mkdir new", "write new/a.txt"])
    }

    @Test("AI-2: a rename whose new path the person filled is a conflict")
    func renameConflict() {
        let files: [String: PlanPathState] = ["a.txt": F.file(F.h1), "b.txt": F.file(F.h3)]
        let open = F.plan([F.renamed("a.txt", "b.txt")], files: files)
        #expect(open.files[0].verdict == .conflict)
        #expect(open.operations.isEmpty)
        let both = F.plan(
            [F.renamed("a.txt", "b.txt")], files: files, resolutions: ["b.txt": .keepBoth])
        #expect(F.ops(both) == ["delete a.txt", "write b.aviary.txt"])
        let take = F.plan(
            [F.renamed("a.txt", "b.txt")], files: files, resolutions: ["b.txt": .takeAgents])
        #expect(F.ops(take) == ["delete a.txt", "write b.txt"])
        #expect(take.operations[1].before == .file(hash: F.h3, mode: 0o644))
    }

    @Test("AI-6: a case-only rename on a volume that ignores case does not lose the file")
    func caseOnlyRename() {
        // The caller's lookup of README.md returned Readme.md (same file); the listing has only
        // Readme.md. Without the listing check the plan would delete the file and write nothing.
        let (statesIn, entries) = F.project(["Readme.md": F.file(F.h1)])
        #expect(entries[""] == ["Readme.md"])
        var states = statesIn
        states["README.md"] = F.file(F.h1)
        let plan = ApplyPlanner.plan(
            ApplyPlanInput(
                changes: [F.renamed("Readme.md", "README.md")], project: states,
                folderEntries: entries))
        #expect(F.ops(plan) == ["delete Readme.md", "write README.md"])
        #expect(plan.operations[1].before == nil)
    }

    // MARK: Folder and file swaps (H11, H19)

    @Test("AI-1: a folder that became a file is emptied, removed, then written")
    func folderBecomesFile() {
        let plan = F.plan(
            [F.deleted("x/a"), F.deleted("x/b"), F.added("x")],
            files: ["x/a": F.file(F.h1), "x/b": F.file(F.h1)])
        #expect(F.ops(plan) == ["delete x/a", "delete x/b", "rmdir x", "write x"])
        #expect(plan.operations[3].before == nil)
    }

    @Test("AI-1: a folder that keeps a file of the person is not removed, so no file replaces it")
    func folderKeepsPersonsFile() {
        let plan = F.plan(
            [F.deleted("x/a"), F.added("x")],
            files: ["x/a": F.file(F.h1), "x/mine": F.file(F.h3)])
        #expect(F.ops(plan) == ["delete x/a"])
        #expect(plan.files.first { $0.path == "x" }?.verdict == .notAppliable(.blockedBy("x")))
    }

    @Test("AI-1: a file that became a folder is deleted, then the folder is made")
    func fileBecomesFolder() {
        let plan = F.plan([F.deleted("x"), F.added("x/a")], files: ["x": F.file(F.h1)])
        #expect(F.ops(plan) == ["delete x", "mkdir x", "write x/a"])
    }

    @Test("AI-4: a file on the path that is not deleted refuses the row")
    func fileOnPathNotDeleted() {
        let plan = F.plan([F.added("x/a")], files: ["x": F.file(F.h1)])
        #expect(plan.files[0].verdict == .notAppliable(.blockedBy("x")))
        #expect(plan.operations.isEmpty)
    }
}
