import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import Testing

@testable import AviaryWorkspace

/// A source run with saved copies, a project and a share, in a temporary tree.
private struct CarryWorld {
    let tree: TempTree
    let data: DataFolder
    let forbidden: ForbiddenFolders
    let source = RunID(generator: ULIDGenerator())
    let run = RunID(generator: ULIDGenerator())
    let vm: VMID = "vm-001"

    init() throws {
        tree = try TempTree("carry")
        try tree.folder("home/Projects/web")
        try tree.write("home/Projects/web/README.md", "base\n")
        let home = URL(fileURLWithPath: tree.full("home"), isDirectory: true)
        data = try DataFolder.open(home: home, storageRoot: tree.full("data"))
        try tree.folder("data/vms/vm-001/share")
        try tree.folder("outside")
        forbidden = ForbiddenFolders(
            homeFolder: tree.full("home"), configRoot: tree.full("home/.aviary"),
            dataFolder: tree.full("data"), systemFolders: [])
    }

    var base: String { "data/runs/\(source.rawValue)/baseline" }
    var head: String { "data/runs/\(source.rawValue)/checkpoints/1" }
    var newBase: String { "data/runs/\(run.rawValue)/baseline" }
    let work = "data/vms/vm-001/share/workspace"

    /// a: applied, b: discarded, c and d: still undecided (c modified, d added).
    func fillSource() throws {
        for (name, text) in [("README.md", "base\n"), ("a.txt", "base a\n"), ("b.txt", "base b\n")]
            + [("c.txt", "base c\n"), (".env", "TOKEN=secret\n")]
        {
            try tree.write("\(base)/\(name)", text)
        }
        for (name, text) in [
            ("README.md", "base\n"), ("a.txt", "agent a\n"), ("b.txt", "agent b\n"),
        ]
            + [("c.txt", "agent c\n"), ("d.txt", "agent d\n")]
        {
            try tree.write("\(head)/\(name)", text)
        }
        try tree.write("\(head)/.git/hooks/pre-commit", "#!/bin/sh\nevil\n", mode: 0o755)
        try tree.write("\(head)/.git/HEAD", "ref: refs/heads/main\n")
    }

    func build(_ carry: WorkspaceCarry, exclude: [String] = []) throws -> WorkspaceBuilder.Outcome {
        let project = try ShareRoot.open(
            path: tree.full("home/Projects/web"), forbidden: forbidden, kind: .project)
        let share = try ShareRoot.open(
            path: tree.full("data/vms/vm-001/share"), forbidden: forbidden, kind: .workspace)
        return try WorkspaceBuilder(data: data, exclude: exclude, mode: .copyOnly).buildCarried(
            carry, project: project, share: share, run: run, vm: vm)
    }

    /// The regular files of a tree with their text, `.git` left out.
    func files(_ relative: String) -> [String: String] {
        let root = tree.full(relative)
        var out: [String: String] = [:]
        let items = FileManager.default.enumerator(atPath: root)
        while let item = items?.nextObject() as? String {
            if item == ".git" || item.hasPrefix(".git/") { continue }
            var st = stat()
            guard lstat(root + "/" + item, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
                continue
            }
            out[item] = tree.read(relative + "/" + item)
        }
        return out
    }

    /// The paths a diff of the new base and the working copy would list (excluded files are
    /// not in the working copy and not listed, as av-diff leaves them out).
    func changed() -> [String] {
        let old = files(newBase).filter { $0.key != ".env" }
        let new = files(work)
        return Set(old.keys).union(new.keys).filter { old[$0] != new[$0] }.sorted()
    }
}

@Suite struct CarriedWorkspaceTests {
    @Test func theResumedRunHoldsTheOldUndecidedChangesAndNotTheDecidedOnes() throws {
        let w = try CarryWorld()
        try w.fillSource()
        _ = try w.build(
            WorkspaceCarry(source: w.source, baseFromHead: ["a.txt"], workFromBase: ["b.txt"]))
        // The working copy is the agent's, with the discarded change taken back.
        #expect(w.tree.read("\(w.work)/a.txt") == "agent a\n")
        #expect(w.tree.read("\(w.work)/b.txt") == "base b\n")
        #expect(w.tree.read("\(w.work)/c.txt") == "agent c\n")
        #expect(w.tree.read("\(w.work)/d.txt") == "agent d\n")
        // The base is the source's, with the applied change in it, as the project has it.
        #expect(w.tree.read("\(w.newBase)/a.txt") == "agent a\n")
        #expect(w.tree.read("\(w.newBase)/c.txt") == "base c\n")
        #expect(w.changed() == ["c.txt", "d.txt"])
        // The agent goes on: its new change joins the old ones.
        try w.tree.write("\(w.work)/e.txt", "agent e\n")
        try w.tree.write("\(w.work)/c.txt", "agent c again\n")
        #expect(w.changed() == ["c.txt", "d.txt", "e.txt"])
        // The source's copies are untouched.
        #expect(w.tree.read("\(w.head)/b.txt") == "agent b\n")
        #expect(w.tree.read("\(w.base)/a.txt") == "base a\n")
    }

    @Test func aRenameMovesBothPaths() throws {
        let w = try CarryWorld()
        try w.tree.write("\(w.base)/old.txt", "x\n")
        try w.tree.write("\(w.head)/new/name.txt", "x\n")
        _ = try w.build(
            WorkspaceCarry(source: w.source, baseFromHead: ["new/name.txt", "old.txt"]))
        #expect(!w.tree.exists("\(w.newBase)/old.txt"))
        #expect(w.tree.read("\(w.newBase)/new/name.txt") == "x\n")
        #expect(w.changed().isEmpty)
    }

    /// Security: the working copy is cleaned as at a fresh start: a secret taken back from the
    /// base and a hook the agent planted in `.git` do not reach the VM.
    @Test func aSecretTakenBackAndAPlantedHookAreCleaned() throws {
        let w = try CarryWorld()
        try w.fillSource()
        let outcome = try w.build(
            WorkspaceCarry(source: w.source, workFromBase: [".env", "b.txt"]))
        #expect(!w.tree.exists("\(w.work)/.env"))
        #expect(outcome.excluded.map(\.path) == [".env"])
        #expect(w.tree.names("\(w.work)/.git/hooks").isEmpty)
        #expect(w.tree.exists("\(w.newBase)/.env"))
    }

    /// Security: a link the agent left in its files is never followed, on either side.
    @Test func linksInTheAgentsFilesAreNotFollowed() throws {
        let w = try CarryWorld()
        try w.fillSource()
        try w.tree.write("outside/secret.txt", "outside secret\n")
        // The source holds a link where the base takes a file from.
        try w.tree.link("\(w.head)/lnk", to: w.tree.full("outside"))
        // The working copy holds a link where a discarded file is put back.
        try w.tree.link("\(w.head)/dir", to: w.tree.full("outside"))
        try w.tree.write("\(w.base)/dir/f.txt", "base f\n")
        _ = try w.build(
            WorkspaceCarry(
                source: w.source, baseFromHead: ["lnk/secret.txt"], workFromBase: ["dir/f.txt"]))
        #expect(!w.tree.exists("\(w.newBase)/lnk/secret.txt"))
        #expect(w.tree.names("outside") == ["secret.txt"])
        #expect(!w.tree.isLink("\(w.work)/dir"))
        #expect(w.tree.read("\(w.work)/dir/f.txt") == "base f\n")
    }

    /// Security: a path that leaves the tree is refused, and nothing reaches the share.
    @Test func aPathThatLeavesTheTreeIsRefused() throws {
        for bad in ["../outside/x", "/etc/passwd", "a//b", "./a", "a/..", ""] {
            let w = try CarryWorld()
            try w.fillSource()
            try w.tree.write("data/runs/\(w.source.rawValue)/x", "x\n")
            #expect(throws: AviaryError.self, "\(bad)") {
                try w.build(WorkspaceCarry(source: w.source, workFromBase: [bad]))
            }
            #expect(!w.tree.exists(w.work), "\(bad)")
            #expect(!w.tree.exists("data/runs/\(w.run.rawValue)/baseline"), "\(bad)")
            #expect(w.tree.names("outside").isEmpty, "\(bad)")
        }
    }

    /// Review S2: a file the source's own exclusions hid is not a deletion. When the new run
    /// no longer excludes it, it is back in the working copy; when it still does, it stays out.
    @Test func aFileOnlyTheSourceExcludedIsNotADeletion() throws {
        for keepsPattern in [false, true] {
            let w = try CarryWorld()
            try w.fillSource()
            try w.tree.write("\(w.base)/config/secrets.yml", "key: 1\n")
            let carry = WorkspaceCarry(source: w.source, sourceExclude: ["config/secrets.yml"])
            _ = try w.build(carry, exclude: keepsPattern ? ["config/secrets.yml"] : [])
            #expect(w.tree.exists("\(w.work)/config/secrets.yml") == !keepsPattern)
            // Still excluded, av-diff leaves it out; no longer excluded, it is unchanged.
            if !keepsPattern { #expect(!w.changed().contains("config/secrets.yml")) }
        }
    }

    @Test func missingCopiesAreNamedAndRefused() throws {
        let w = try CarryWorld()
        #expect(WorkspaceBuilder.carryProblem(data: w.data, source: w.source) != nil)
        try w.tree.write("\(w.base)/a.txt", "a\n")
        #expect(WorkspaceBuilder.carryProblem(data: w.data, source: w.source) != nil)
        #expect(throws: AviaryError.self) { try w.build(WorkspaceCarry(source: w.source)) }
        #expect(!w.tree.exists(w.work))
        try w.tree.write("\(w.head)/a.txt", "b\n")
        #expect(WorkspaceBuilder.carryProblem(data: w.data, source: w.source) == nil)
        // A link in place of the final copy is not a copy.
        try FileManager.default.removeItem(atPath: w.tree.full(w.head))
        try w.tree.link(w.head, to: w.tree.full(w.base))
        #expect(WorkspaceBuilder.carryProblem(data: w.data, source: w.source) != nil)
    }
}
