import AviaryKit
import AviaryTestSupport
import AviaryWorkspace
import Foundation
import Testing

@testable import AviaryChanges

/// Planning: hostile rows, order properties, determinism and size. The
/// change set is untrusted, so every refusal is tested with the input it exists to stop.
@Suite struct PlanHostileTests {
    typealias F = PlanFixture

    // MARK: Refused rows

    @Test(
        "Bad, excluded and git paths are refused and never written",
        arguments: [
            "", "/etc/passwd", "../x", "a/../../x", "a\u{0}b", "a//b", "./a", ".git/config",
            "sub/.GIT/hooks/pre-commit", "x/.Git", ".aviary-tmp-0123456789abcdef", ".env",
            "deep/.env.local", "keys/server.pem", "id_rsa", "home/.netrc",
        ])
    func refusedPaths(_ path: String) {
        for change in [
            F.added(path), F.deleted(path), F.renamed(path, "ok.txt"), F.renamed("ok.txt", path),
        ] {
            let plan = F.plan([change], files: ["ok.txt": F.file(F.h1), path: F.file(F.h1)])
            if case .notAppliable = plan.files[0].verdict {
            } else {
                Issue.record("\(change) was not refused: \(plan.files[0].verdict)")
            }
            #expect(plan.files[0].outcome == .refused)
            #expect(plan.operations.isEmpty)
        }
    }

    @Test("An auth file by name alone is applied; av-diff leaves out one with a token")
    func authFileByName() {
        let plan = F.plan([F.added(".npmrc")], files: ["x": F.file(F.h1)])
        #expect(F.ops(plan) == ["write .npmrc"])
    }

    @Test("An extra exclude pattern refuses the path")
    func extraPattern() {
        let plan = ApplyPlanner.plan(
            ApplyPlanInput(
                changes: [F.added("secrets/a.txt")],
                exclusions: Exclusions(extraPatterns: ["secrets"])))
        #expect(
            plan.files[0].verdict == .notAppliable(.excluded("matches the exclude pattern secrets"))
        )
        #expect(plan.operations.isEmpty)
    }

    @Test("Type changes, links, special files and folders are never planned")
    func refusedKinds() {
        let rows: [(PlanChange, PlanRefusal)] = [
            (
                PlanChange(path: "t", kind: .typeChanged, base: F.file(F.h1), agent: .symlink),
                .typeChanged
            ),
            (PlanChange(path: "l", kind: .added, base: .absent, agent: .symlink), .symlink),
            (PlanChange(path: "p", kind: .added, base: .absent, agent: .other), .special),
            (PlanChange(path: "d", kind: .added, base: .absent, agent: .directory), .folder),
            (PlanChange(path: "o", kind: .deleted, base: .other, agent: .absent), .special),
            (
                PlanChange(
                    path: "n", kind: .added, base: .absent, agent: F.file(F.h1),
                    flags: [.notAppliable], reason: "a symlink"), .flagged("a symlink")
            ),
            (
                PlanChange(
                    path: "s", kind: .added, base: .absent, agent: F.file(F.h1), flags: [.special]),
                .flagged("special")
            ),
            (
                PlanChange(path: "h", kind: .added, base: .absent, agent: F.file("ABC")),
                .invalidInput("a hash that is not 64 lowercase hex digits")
            ),
            (
                PlanChange(path: "k", kind: .added, base: F.file(F.h1), agent: F.file(F.h2)),
                .invalidInput("B and A do not fit the kind added")
            ),
            (
                PlanChange(path: "m", kind: .modeChanged, base: F.file(F.h1), agent: F.file(F.h2)),
                .invalidInput("B and A do not fit the kind mode-changed")
            ),
            (
                PlanChange(
                    path: "q", kind: .added, oldPath: "z", base: .absent, agent: F.file(F.h1)),
                .invalidInput("an old path on a row that is not a rename")
            ),
            (
                PlanChange(path: "r", kind: .renamed, base: F.file(F.h1), agent: F.file(F.h1)),
                .invalidInput("a rename without its old path")
            ),
            (
                PlanChange(
                    path: "r2", kind: .renamed, oldPath: "r2", base: F.file(F.h1),
                    agent: F.file(F.h1)),
                .invalidInput("a rename onto its own path")
            ),
        ]
        for (change, refusal) in rows {
            let plan = F.plan([change])
            #expect(plan.files[0].verdict == .notAppliable(refusal), "\(change.path)")
            #expect(plan.operations.isEmpty)
        }
    }

    @Test("A link, special file or unremoved folder in the project refuses the row")
    func projectNotRegular() {
        let cases: [([String: PlanPathState], PlanChange, PlanRefusal)] = [
            (["a": .symlink], F.added("a/x"), .folderOnPathNotFolder("a")),
            (["a": .other], F.added("a/x"), .folderOnPathNotFolder("a")),
            (
                ["a": .directory, "a/b": .symlink], F.deleted("a/b/x"),
                .folderOnPathNotFolder("a/b")
            ),
            (["a": .symlink], F.modified("a"), .projectPathNotRegular),
            (["a": .other], F.deleted("a"), .projectPathNotRegular),
            (["a": .directory], F.deleted("a"), .projectPathNotRegular),
            (["a": .directory], F.added("a"), .blockedBy("a")),
        ]
        for (states, change, refusal) in cases {
            let plan = ApplyPlanner.plan(ApplyPlanInput(changes: [change], project: states))
            #expect(plan.files[0].verdict == .notAppliable(refusal), "\(change.path)")
            #expect(plan.operations.isEmpty)
        }
    }

    // MARK: Rows against each other

    @Test(
        "Two changes that fold to one name are both refused",
        arguments: [
            ("Readme.md", "README.md"), ("caf\u{E9}.txt", "cafe\u{301}.txt"),
            ("STRASSE", "strasse"),
        ])
    func foldToOneName(_ a: String, _ b: String) {
        let plan = F.plan([F.added(a), F.added(b, F.h3)], files: ["x": F.file(F.h1)])
        #expect(plan.files.allSatisfy { $0.outcome == .refused })
        #expect(plan.operations.isEmpty)
    }

    @Test("A new name that folds to a different existing name is refused")
    func foldsToExistingName() {
        let plan = F.plan([F.added("docs/README.md")], files: ["docs/Readme.md": F.file(F.h1)])
        #expect(plan.files[0].verdict == .notAppliable(.blockedBy("docs/Readme.md")))
        #expect(plan.operations.isEmpty)
        let folder = F.plan([F.added("Docs/a.md")], files: ["docs/b.md": F.file(F.h1)])
        #expect(folder.files[0].verdict == .notAppliable(.blockedBy("docs")))
        #expect(folder.operations.isEmpty)
    }

    @Test("A delete and an add that differ only in case are allowed, delete first")
    func caseChangeAcrossRows() {
        let plan = F.plan(
            [F.deleted("Readme.md"), F.added("README.md")], files: ["Readme.md": F.file(F.h1)])
        #expect(F.ops(plan) == ["delete Readme.md", "write README.md"])
    }

    @Test("A rename onto a path another change writes refuses both")
    func renameOntoWrittenPath() {
        let plan = F.plan(
            [F.renamed("a.txt", "b.txt"), F.modified("b.txt")],
            files: ["a.txt": F.file(F.h1), "b.txt": F.file(F.h1)])
        #expect(plan.files.allSatisfy { $0.outcome == .refused })
        #expect(plan.operations.isEmpty)
        let twice = F.plan(
            [F.renamed("a.txt", "c.txt"), F.renamed("b.txt", "c.txt")],
            files: ["a.txt": F.file(F.h1), "b.txt": F.file(F.h1)])
        #expect(twice.files.allSatisfy { $0.outcome == .refused })
        #expect(twice.operations.isEmpty)
    }

    @Test("A path under a path written as a file refuses both")
    func underWrittenFile() {
        let plan = F.plan([F.added("a"), F.added("A/b/c")], files: ["x": F.file(F.h1)])
        #expect(plan.files.allSatisfy { $0.verdict == .notAppliable(.underWrittenFile("A")) })
        #expect(plan.operations.isEmpty)
    }

    @Test("Two rows that create one folder spelled two ways are refused")
    func folderSpellings() {
        let plan = F.plan([F.added("New/a"), F.added("new/b")], files: ["x": F.file(F.h1)])
        #expect(plan.files.allSatisfy { $0.outcome == .refused })
        #expect(plan.operations.isEmpty)
    }

    @Test("Duplicate rows of one path are both refused")
    func duplicateRows() {
        let plan = F.plan([F.added("a"), F.added("a")], files: ["x": F.file(F.h1)])
        #expect(plan.files.allSatisfy { $0.outcome == .refused })
    }

    // MARK: Order

    static let order: [JournalOperationKind] = [.delete, .rmdir, .mkdir, .write, .chmod]

    /// A mixed change set over a generated project.
    static func mixed(seed: UInt64, count: Int) -> (ApplyPlanInput, [String: PlanPathState]) {
        var rng = SplitMix(seed)
        var files: [String: PlanPathState] = [:]
        var changes: [PlanChange] = []
        var used = Set<String>()
        for i in 0..<count {
            let depth = Int(rng.next() % 4)
            var parts = (0..<depth).map { _ in "d\(rng.next() % 6)" }
            parts.append("f\(i).txt")
            let path = parts.joined(separator: "/")
            guard used.insert(path).inserted else { continue }
            switch rng.next() % 5 {
            case 0: changes.append(F.added(path))
            case 1:
                files[path] = F.file(F.h1)
                changes.append(F.deleted(path))
            case 2:
                files[path] = F.file(rng.next() % 3 == 0 ? F.h3 : F.h1)
                changes.append(F.modified(path))
            case 3:
                files[path] = F.file(F.h1)
                changes.append(
                    PlanChange(
                        path: path, kind: .modeChanged, base: F.file(F.h1),
                        agent: F.file(F.h1, 0o755)))
            default:
                files[path] = F.file(F.h3)
            }
        }
        let (states, entries) = F.project(files)
        return (
            ApplyPlanInput(
                changes: changes, project: states, folderEntries: entries, tempSeed: seed),
            states
        )
    }

    static func checkOrder(_ plan: ApplyPlan, project: [String: PlanPathState]) {
        let ops = plan.operations
        #expect(ops.enumerated().allSatisfy { $0.offset == $0.element.seq })
        let ranks = ops.map { order.firstIndex(of: $0.op)! }
        #expect(ranks == ranks.sorted(), "phases out of H19 order")
        let depth = { (p: String) in p.split(separator: "/").count }
        for kind in [JournalOperationKind.delete, .rmdir] {
            let d = ops.filter { $0.op == kind }.map { depth($0.path) }
            #expect(d == d.sorted(by: >), "\(kind) not deepest first")
        }
        let m = ops.filter { $0.op == .mkdir }.map { depth($0.path) }
        #expect(m == m.sorted(), "mkdir not parents first")
        var made: [String: Int] = [:]
        var removed: [String: Int] = [:]
        for op in ops where op.op == .mkdir { made[op.path] = op.seq }
        for op in ops where op.op == .rmdir { removed[op.path] = op.seq }
        // No write or mkdir before its parent exists.
        for op in ops where op.op == .write || op.op == .mkdir {
            var prefix = ""
            for part in op.path.split(separator: "/").dropLast() {
                prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
                if let seq = made[prefix] {
                    #expect(seq < op.seq, "\(op.path) before mkdir \(prefix)")
                } else {
                    #expect(project[prefix] == .directory, "\(op.path) has no parent \(prefix)")
                    #expect(removed[prefix] == nil, "\(op.path) under removed \(prefix)")
                }
            }
        }
        // No rmdir of a folder that keeps a file.
        let deleted = Set(ops.filter { $0.op == .delete }.map(\.path))
        let written = ops.filter { $0.op == .write || $0.op == .mkdir }.map(\.path)
        for (folder, seq) in removed {
            for (path, state) in project where path.hasPrefix(folder + "/") {
                if case .file = state {
                    #expect(deleted.contains(path), "rmdir \(folder) keeps \(path)")
                }
                if state == .directory { #expect((removed[path] ?? .max) < seq) }
            }
            #expect(!written.contains { $0.hasPrefix(folder + "/") })
        }
    }

    @Test(
        "Order properties hold on generated change sets",
        arguments: [1, 2, 3, 4, 5] as [UInt64])
    func orderProperties(_ seed: UInt64) {
        let (input, project) = Self.mixed(seed: seed, count: 400)
        let plan = ApplyPlanner.plan(input)
        #expect(plan.operations.contains { $0.op == .rmdir })
        Self.checkOrder(plan, project: project)
    }

    @Test("Temporary names are well formed, distinct and only on writes and deletes")
    func temporaryNames() {
        let (input, _) = Self.mixed(seed: 9, count: 400)
        let plan = ApplyPlanner.plan(input)
        var seen = Set<String>()
        for op in plan.operations {
            if op.op == .write || op.op == .delete {
                let name = try! #require(op.tempName)
                #expect(ProjectRoot.isTemporaryName(name))
                #expect(seen.insert(name).inserted)
            } else {
                #expect(op.tempName == nil)
            }
        }
    }

    // MARK: Determinism and size

    @Test("The same input gives the same plan byte for byte, in any row order")
    func determinism() throws {
        let (input, _) = Self.mixed(seed: 11, count: 2000)
        let first = try F.encoded(ApplyPlanner.plan(input))
        #expect(try F.encoded(ApplyPlanner.plan(input)) == first)
        var shuffled = input
        var rng = SplitMix(3)
        shuffled.changes.shuffle(using: &rng)
        #expect(try F.encoded(ApplyPlanner.plan(shuffled)) == first)
        shuffled.changes.reverse()
        #expect(try F.encoded(ApplyPlanner.plan(shuffled)) == first)
    }

    /// The limit is 60 seconds of this thread's own processor time for 200,000 rows in a debug
    /// build (the limit caps a change set at 200,000 files); measured about 12 seconds on the build
    /// Mac.
    /// The time on the clock would also count the other work of a busy Mac. A plan whose cost
    /// grows with the square of the rows is far above the limit.
    @Test("200,000 changes are planned within 60 seconds of processor time")
    func largeChangeSet() {
        let (input, project) = Self.mixed(seed: 21, count: 200_000)
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let plan = ApplyPlanner.plan(input)
        let seconds = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
        #expect(!checksTime || seconds < 60, "took \(seconds) s")
        #expect(plan.files.count == input.changes.count)
        Self.checkOrder(plan, project: project)
    }
}

/// A seeded generator, so generated inputs are the same on every run.
struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
