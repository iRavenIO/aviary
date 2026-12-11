import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

// `MacSyncTake` (next version plan, E6): one file changed on both sides takes the Mac's
// version. Temporary folders stand for the Mac's folder, the baseline and the workspace;
// nothing reads the real `~/.aviary` or Application Support.

private struct TakeFixture {
    let root: URL
    let mac: URL
    let base: URL
    let work: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-take-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        mac = root.appendingPathComponent("mac", isDirectory: true)
        base = root.appendingPathComponent("base", isDirectory: true)
        work = root.appendingPathComponent("work", isDirectory: true)
        for folder in [mac, base, work] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func write(_ text: String, _ path: String, in folder: URL) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func read(_ path: String, in folder: URL) -> String? {
        FileManager.default.contents(atPath: folder.appendingPathComponent(path).path)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    /// Base "one", the agent's "agent" in the workspace, the Mac's "mac".
    func conflict(_ path: String) throws {
        try write("one", path, in: base)
        try write("agent", path, in: work)
        try write("mac", path, in: mac)
    }

    static func identity(_ url: URL) throws -> FolderIdentity {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw CocoaError(.fileNoSuchFile) }
        return FolderIdentity(device: UInt64(bitPattern: Int64(info.st_dev)), inode: info.st_ino)
    }

    func roots() throws -> MacSyncRoots {
        MacSyncRoots(
            mac: mac.path, macIdentity: try Self.identity(mac), baseline: base.path,
            baselineIdentity: try Self.identity(base), workspace: work.path,
            workspaceIdentity: try Self.identity(work))
    }
}

@Suite struct MacSyncTakeTests {
    private let run = RunID(generator: ULIDGenerator())

    private func take(
        _ f: TakeFixture, _ path: String, gate: MacSyncGate? = MacSyncGate(),
        roots: MacSyncRoots? = nil
    ) throws(AviaryError) {
        let roots = (try? roots ?? f.roots())!
        try MacSyncTake.take(run: run, roots: roots, path: path, gate: gate, forbidden: [])
    }

    @Test func aConflictTakesTheMacsVersionOnBothSides() throws {
        let f = try TakeFixture()
        defer { f.remove() }
        try f.conflict("src/a.txt")
        try take(f, "src/a.txt")
        #expect(f.read("src/a.txt", in: f.work) == "mac")
        #expect(f.read("src/a.txt", in: f.base) == "mac")
        #expect(f.read("src/a.txt", in: f.mac) == "mac")
    }

    /// Security (review N1): the notice the person saw may be old. A take never removes the
    /// agent's file when the Mac's file is gone now.
    @Test func aMacDeletionIsRefusedAndKeepsTheAgentsFile() throws {
        let f = try TakeFixture()
        defer { f.remove() }
        try f.conflict("a.txt")
        try FileManager.default.removeItem(at: f.mac.appendingPathComponent("a.txt"))
        #expect {
            try take(f, "a.txt")
        } throws: { error in
            (error as? AviaryError)?.message.contains("no longer exists on the Mac") == true
                && !(error as? AviaryError)!.message.contains("a.txt")
        }
        #expect(f.read("a.txt", in: f.work) == "agent")
        #expect(f.read("a.txt", in: f.base) == "one")
    }

    /// Security (review N1): the take is judged on the sides as they are now. A path that is
    /// no longer changed on both sides is refused and nothing is written.
    @Test func aPathThatIsNoLongerAConflictIsRefused() throws {
        let f = try TakeFixture()
        defer { f.remove() }
        // The Mac went back to the baseline: only the agent changed it.
        try f.conflict("back.txt")
        try f.write("one", "back.txt", in: f.mac)
        // The agent's file now equals the Mac's.
        try f.conflict("same.txt")
        try f.write("mac", "same.txt", in: f.work)
        // The agent undid its change: the normal sync brings the Mac's file in.
        try f.conflict("undone.txt")
        try f.write("one", "undone.txt", in: f.work)
        for path in ["back.txt", "same.txt", "undone.txt"] {
            #expect {
                try take(f, path)
            } throws: { error in
                (error as? AviaryError)?.message.contains("no longer changed on both sides")
                    == true
            }
        }
        #expect(f.read("back.txt", in: f.work) == "agent")
        #expect(f.read("back.txt", in: f.base) == "one")
        #expect(f.read("same.txt", in: f.base) == "one")
        #expect(f.read("undone.txt", in: f.work) == "one")
        #expect(f.read("undone.txt", in: f.base) == "one")
    }

    /// Security: a link in a parent on the Mac side is never followed, so a file outside the
    /// project can't reach the VM.
    @Test func aLinkInAParentIsRefusedAndNothingIsWritten() throws {
        let f = try TakeFixture()
        defer { f.remove() }
        let outside = f.root.appendingPathComponent("outside", isDirectory: true)
        try f.write("secret", "a.txt", in: outside)
        try FileManager.default.createSymbolicLink(
            at: f.mac.appendingPathComponent("sub"), withDestinationURL: outside)
        try f.write("one", "sub/a.txt", in: f.base)
        try f.write("agent", "sub/a.txt", in: f.work)
        #expect(throws: AviaryError.self) { try take(f, "sub/a.txt") }
        #expect(f.read("sub/a.txt", in: f.work) == "agent")
        #expect(f.read("sub/a.txt", in: f.base) == "one")
    }

    /// Security: a link at the target on the workspace side is refused, not written through.
    @Test func aLinkAtTheTargetIsRefused() throws {
        let f = try TakeFixture()
        defer { f.remove() }
        let outside = f.root.appendingPathComponent("outside.txt")
        try Data("host".utf8).write(to: outside)
        try f.write("mac", "a.txt", in: f.mac)
        try f.write("one", "a.txt", in: f.base)
        try FileManager.default.createSymbolicLink(
            at: f.work.appendingPathComponent("a.txt"), withDestinationURL: outside)
        #expect(throws: AviaryError.self) { try take(f, "a.txt") }
        #expect(try String(contentsOf: outside, encoding: .utf8) == "host")
        #expect(f.read("a.txt", in: f.base) == "one")
    }

    @Test func aGitPathOrABadPathIsRefused() throws {
        let f = try TakeFixture()
        defer { f.remove() }
        try f.conflict(".git/config")
        for path in [".git/config", "../a.txt", "/etc/hosts", "a//b", ""] {
            #expect(throws: AviaryError.self) { try take(f, path) }
        }
        #expect(f.read(".git/config", in: f.work) == "agent")
    }

    @Test func aSwappedRootIsRefused() throws {
        let f = try TakeFixture()
        defer { f.remove() }
        try f.conflict("a.txt")
        var roots = try f.roots()
        roots.workspaceIdentity = try TakeFixture.identity(f.root)
        #expect(throws: AviaryError.self) { try take(f, "a.txt", roots: roots) }
        #expect(f.read("a.txt", in: f.work) == "agent")
    }

    /// An apply, an Undo or a Finish holds the gate: the take is refused, nothing written.
    @Test func aHeldGateRefusesTheTake() throws {
        let f = try TakeFixture()
        defer { f.remove() }
        try f.conflict("a.txt")
        let gate = MacSyncGate()
        gate.hold(run)
        #expect(throws: AviaryError.self) { try take(f, "a.txt", gate: gate) }
        #expect(f.read("a.txt", in: f.work) == "agent")
        #expect(f.read("a.txt", in: f.base) == "one")
        gate.release(run)
        try take(f, "a.txt", gate: gate)
        #expect(f.read("a.txt", in: f.work) == "mac")
    }

    /// A take runs alone: no ticket is given meanwhile, a ticket from before can't write, and
    /// a hold waits for it.
    @Test func aTakeRunsAloneThroughTheGate() {
        let gate = MacSyncGate()
        let before = gate.ticket(run) ?? 0
        let ran = gate.take(run) { () -> Bool in
            #expect(gate.ticket(run) == nil)
            #expect(gate.write(run, ticket: before) { true } == nil)
            return true
        }
        #expect(ran == true)
        #expect(gate.write(run, ticket: before) { true } == nil)
        #expect(gate.write(run, ticket: gate.ticket(run) ?? 0) { true } == true)
    }
}
