import Darwin
import Foundation
import Testing

@testable import AviaryChanges

/// Three project roots (the Mac folder, the baseline, the workspace) and a folder outside them,
/// in one temporary folder. Never under the real `~/.aviary` or the data folder.
private final class SyncFixture {
    let top: String
    var mac: String { top + "/mac" }
    var base: String { top + "/base" }
    var work: String { top + "/work" }
    var outside: String { top + "/outside" }

    init() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macsync-\(UUID().uuidString)"
        ).path
        try FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        top = URL(fileURLWithPath: tmp).resolvingSymlinksInPath().path
        for folder in [mac, base, work, outside] {
            try FileManager.default.createDirectory(
                atPath: folder, withIntermediateDirectories: true)
        }
    }

    deinit {
        try? FileManager.default.removeItem(atPath: top)
    }

    func writer() throws -> MacSyncWriter {
        func root(_ path: String) throws -> ProjectRoot {
            try ProjectRoot(path: path, expected: SafeFSFixture.identity(of: path), forbidden: [])
        }
        return MacSyncWriter(mac: try root(mac), base: try root(base), work: try root(work))
    }

    func put(_ side: String, _ relative: String, _ text: String, mode: mode_t = 0o644) throws {
        let path = side + "/" + relative
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw SafeFSError.system(call: "open", path: path, errno: errno) }
        defer { Darwin.close(fd) }
        let bytes = Array(text.utf8)
        guard bytes.withUnsafeBytes({ Darwin.write(fd, $0.baseAddress, $0.count) }) == bytes.count,
            fchmod(fd, mode) == 0
        else { throw SafeFSError.system(call: "write", path: path, errno: errno) }
    }

    /// The same file on the three sides.
    func putAll(_ relative: String, _ text: String, mode: mode_t = 0o644) throws {
        for side in [mac, base, work] { try put(side, relative, text, mode: mode) }
    }

    func read(_ side: String, _ relative: String) -> String? {
        guard let data = FileManager.default.contents(atPath: side + "/" + relative) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    func exists(_ side: String, _ relative: String) -> Bool {
        var st = stat()
        return lstat(side + "/" + relative, &st) == 0
    }

    func mode(_ side: String, _ relative: String) -> mode_t {
        var st = stat()
        precondition(lstat(side + "/" + relative, &st) == 0)
        return st.st_mode & 0o7777
    }

    /// The names in a folder, without the temporary names a failed write could leave.
    func names(_ folder: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder))?.sorted() ?? []
    }

    /// The planner's step for `relative`, read from the disk as the watcher will.
    func plan(_ relative: String) -> MacSyncStep {
        let parts = relative.split(separator: "/").map(String.init)
        let name = parts.last!
        var fds: [Int32?] = []
        for side in [mac, base, work] {
            let rootFd = Darwin.open(side, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            fds.append(MacCopyCompare.openFolder(root: rootFd, parts: parts.dropLast()))
            if let last = fds.last, last != rootFd { Darwin.close(rootFd) }
        }
        defer { for fd in fds { if let fd { Darwin.close(fd) } } }
        let entries = fds.map { MacCopyCompare.entry(parent: $0, name: name) }
        let macBase = !MacCopyCompare.differs(macParent: fds[0], baseParent: fds[1], name: name)
        let workBase = !MacCopyCompare.differs(macParent: fds[2], baseParent: fds[1], name: name)
        let macWork = !MacCopyCompare.differs(macParent: fds[0], baseParent: fds[2], name: name)
        return MacSyncPlan.step(
            mac: macBase ? entries[1] : entries[0], base: entries[1],
            work: workBase ? entries[1] : entries[2], sameMacWork: macWork)
    }
}

/// Runs `body` once, at the first SafeFS call named `call`, and lets the call go on.
private final class OnCall: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    let call: SafeFSCall
    let body: @Sendable () -> Void

    init(_ call: SafeFSCall, _ body: @escaping @Sendable () -> Void) {
        self.call = call
        self.body = body
    }

    var fault: FaultPoint {
        FaultPoint { [self] seen, _ in
            lock.lock()
            let run = seen == call && !done
            if run { done = true }
            lock.unlock()
            if run { body() }
            return nil
        }
    }
}

struct MacSyncWriterTests {
    // MARK: The steps

    @Test func aChangedFileIsBroughtInOnBothSidesWithItsMode() throws {
        let fx = try SyncFixture()
        try fx.putAll("src/a.sh", "old")
        try fx.put(fx.mac, "src/a.sh", "new content", mode: 0o755)
        #expect(fx.plan("src/a.sh") == .bringIn)

        #expect(try fx.writer().bringIn("src/a.sh") == .written)

        for side in [fx.work, fx.base] {
            #expect(fx.read(side, "src/a.sh") == "new content")
            #expect(fx.mode(side, "src/a.sh") == 0o755)
        }
        #expect(fx.names(fx.work + "/src") == ["a.sh"])
        #expect(fx.plan("src/a.sh") == .same)
    }

    /// E5: a further folder's copy is its own workspace; the write happens once, no conflict.
    @Test func aCopyThatIsItsOwnWorkspaceIsWrittenOnce() throws {
        let fx = try SyncFixture()
        for side in [fx.mac, fx.base] { try fx.put(side, "src/a.txt", "old") }
        try fx.put(fx.mac, "src/a.txt", "new")
        func root(_ path: String) throws -> ProjectRoot {
            try ProjectRoot(path: path, expected: SafeFSFixture.identity(of: path), forbidden: [])
        }
        let writer = MacSyncWriter(
            mac: try root(fx.mac), base: try root(fx.base), work: try root(fx.base))
        #expect(try writer.bringIn("src/a.txt") == .written)
        #expect(fx.read(fx.base, "src/a.txt") == "new")
        #expect(fx.names(fx.base + "/src") == ["a.txt"])
        try fx.put(fx.mac, "gone.txt", "x")
        try fx.put(fx.base, "gone.txt", "x")
        try FileManager.default.removeItem(atPath: fx.mac + "/gone.txt")
        #expect(try writer.bringIn("gone.txt") == .written)
        #expect(!fx.exists(fx.base, "gone.txt"))
    }

    @Test func aDeletionOnTheMacRemovesTheFileOnBothSides() throws {
        let fx = try SyncFixture()
        try fx.putAll("gone.txt", "text")
        try FileManager.default.removeItem(atPath: fx.mac + "/gone.txt")
        #expect(fx.plan("gone.txt") == .bringIn)

        #expect(try fx.writer().bringIn("gone.txt") == .written)

        #expect(!fx.exists(fx.work, "gone.txt"))
        #expect(!fx.exists(fx.base, "gone.txt"))
    }

    @Test func aNewFileInANewFolderIsBroughtIn() throws {
        let fx = try SyncFixture()
        try fx.put(fx.mac, "new/deep/file.txt", "hello", mode: 0o600)
        #expect(fx.plan("new/deep/file.txt") == .bringIn)

        #expect(try fx.writer().bringIn("new/deep/file.txt") == .written)

        for side in [fx.work, fx.base] {
            #expect(fx.read(side, "new/deep/file.txt") == "hello")
            #expect(fx.mode(side, "new/deep/file.txt") == 0o600)
        }
    }

    @Test func aWorkspaceThatDiffersBeforeTheWriteIsAConflict() throws {
        let fx = try SyncFixture()
        try fx.putAll("a.txt", "old")
        try fx.put(fx.mac, "a.txt", "mac")
        try fx.put(fx.work, "a.txt", "agent")

        #expect(try fx.writer().bringIn("a.txt") == .conflict)

        #expect(fx.read(fx.work, "a.txt") == "agent")
        #expect(fx.read(fx.base, "a.txt") == "old")
    }

    @Test func aModeChangeInTheWorkspaceIsAConflict() throws {
        let fx = try SyncFixture()
        try fx.putAll("a.txt", "old")
        try fx.put(fx.mac, "a.txt", "mac")
        #expect(chmod(fx.work + "/a.txt", 0o755) == 0)

        #expect(try fx.writer().bringIn("a.txt") == .conflict)

        #expect(fx.read(fx.work, "a.txt") == "old")
        #expect(fx.read(fx.base, "a.txt") == "old")
    }

    // MARK: The race

    @Test func theWorkspaceChangedJustBeforeTheRenameWritesNothing() throws {
        let fx = try SyncFixture()
        try fx.putAll("a.txt", "old")
        try fx.put(fx.mac, "a.txt", "mac")
        let workFile = fx.work + "/a.txt"
        let agent = OnCall(.rename) {
            let handle = FileHandle(forWritingAtPath: workFile)!
            handle.write(Data("agent!".utf8))
            handle.closeFile()
        }
        var writer = try fx.writer()
        writer.workFault = agent.fault

        #expect(try writer.bringIn("a.txt") == .conflict)

        #expect(fx.read(fx.work, "a.txt") == "agent!")
        #expect(fx.read(fx.base, "a.txt") == "old")
        #expect(fx.names(fx.work) == ["a.txt"])
    }

    @Test func aFileTheAgentCreatesJustBeforeTheRenameIsKept() throws {
        let fx = try SyncFixture()
        try fx.put(fx.mac, "a.txt", "mac")
        let workFile = fx.work + "/a.txt"
        let agent = OnCall(.rename) {
            FileManager.default.createFile(atPath: workFile, contents: Data("agent".utf8))
        }
        var writer = try fx.writer()
        writer.workFault = agent.fault

        #expect(try writer.bringIn("a.txt") == .conflict)

        #expect(fx.read(fx.work, "a.txt") == "agent")
        #expect(!fx.exists(fx.base, "a.txt"))
    }

    @Test func aFileTheAgentChangesJustBeforeADeletionIsKept() throws {
        let fx = try SyncFixture()
        try fx.putAll("a.txt", "old")
        try FileManager.default.removeItem(atPath: fx.mac + "/a.txt")
        let workFile = fx.work + "/a.txt"
        let agent = OnCall(.rename) {
            let handle = FileHandle(forWritingAtPath: workFile)!
            handle.write(Data("agent!".utf8))
            handle.closeFile()
        }
        var writer = try fx.writer()
        writer.workFault = agent.fault

        #expect(try writer.bringIn("a.txt") == .conflict)

        #expect(fx.read(fx.work, "a.txt") == "agent!")
        #expect(fx.read(fx.base, "a.txt") == "old")
    }

    // MARK: A failure between the two sides

    @Test func aFailureBeforeTheBaselineWriteIsRepairedAsAdopt() throws {
        let fx = try SyncFixture()
        try fx.putAll("a.txt", "old")
        try fx.put(fx.mac, "a.txt", "mac", mode: 0o755)
        var writer = try fx.writer()
        writer.baseFault = FaultRecorder(failAt: 0).fault

        #expect(throws: SafeFSError.self) { try writer.bringIn("a.txt") }

        #expect(fx.read(fx.work, "a.txt") == "mac")
        #expect(fx.read(fx.base, "a.txt") == "old")
        #expect(fx.names(fx.base) == ["a.txt"])
        #expect(fx.plan("a.txt") == .adopt)

        #expect(try fx.writer().adopt("a.txt") == .written)
        #expect(fx.read(fx.base, "a.txt") == "mac")
        #expect(fx.mode(fx.base, "a.txt") == 0o755)
        #expect(fx.plan("a.txt") == .same)
    }

    @Test func aFailedDeletionBeforeTheBaselineIsRepairedAsAdopt() throws {
        let fx = try SyncFixture()
        try fx.putAll("a.txt", "old")
        try FileManager.default.removeItem(atPath: fx.mac + "/a.txt")
        var writer = try fx.writer()
        writer.baseFault = FaultRecorder(failAt: 0).fault

        #expect(throws: SafeFSError.self) { try writer.bringIn("a.txt") }
        #expect(!fx.exists(fx.work, "a.txt"))
        #expect(fx.plan("a.txt") == .adopt)

        #expect(try fx.writer().adopt("a.txt") == .written)
        #expect(!fx.exists(fx.base, "a.txt"))
    }

    @Test func adoptWritesNothingWhenTheWorkspaceNoLongerEqualsTheMac() throws {
        let fx = try SyncFixture()
        try fx.putAll("a.txt", "old")
        try fx.put(fx.mac, "a.txt", "mac")
        try fx.put(fx.work, "a.txt", "agent")

        #expect(try fx.writer().adopt("a.txt") == .conflict)
        #expect(fx.read(fx.base, "a.txt") == "old")
    }

    // MARK: Force

    @Test func forceSkipsTheRecheckOnly() throws {
        let fx = try SyncFixture()
        try fx.putAll("a.txt", "old")
        try fx.put(fx.mac, "a.txt", "mac")
        try fx.put(fx.work, "a.txt", "agent")

        #expect(try fx.writer().bringIn("a.txt", force: true) == .written)

        #expect(fx.read(fx.work, "a.txt") == "mac")
        #expect(fx.read(fx.base, "a.txt") == "mac")
    }

    @Test func forceStillRefusesALinkAndGit() throws {
        let fx = try SyncFixture()
        try fx.put(fx.outside, "secret", "secret")
        try fx.put(fx.mac, "a.txt", "mac")
        try FileManager.default.createSymbolicLink(
            atPath: fx.work + "/a.txt", withDestinationPath: fx.outside + "/secret")
        try fx.put(fx.mac, ".git/config", "evil")

        #expect(throws: SafeFSError.symlink(part: "a.txt")) {
            try fx.writer().bringIn("a.txt", force: true)
        }
        #expect(throws: SafeFSError.gitFolder(path: ".git/config")) {
            try fx.writer().bringIn(".git/config", force: true)
        }
        #expect(fx.read(fx.outside, "secret") == "secret")
        #expect(!fx.exists(fx.work, ".git"))
    }

    // MARK: Refusals

    @Test func aLinkAtTheTargetIsRefusedOnEverySide() throws {
        let fx = try SyncFixture()
        try fx.put(fx.outside, "secret", "secret")
        try fx.putAll("a.txt", "old")
        try fx.put(fx.mac, "a.txt", "mac")
        try FileManager.default.removeItem(atPath: fx.work + "/a.txt")
        try FileManager.default.createSymbolicLink(
            atPath: fx.work + "/a.txt", withDestinationPath: fx.outside + "/secret")
        #expect(throws: SafeFSError.symlink(part: "a.txt")) { try fx.writer().bringIn("a.txt") }
        #expect(fx.read(fx.outside, "secret") == "secret")
        #expect(fx.read(fx.base, "a.txt") == "old")

        try fx.put(fx.work, "b.txt", "old")
        try fx.put(fx.base, "b.txt", "old")
        try FileManager.default.createSymbolicLink(
            atPath: fx.mac + "/b.txt", withDestinationPath: fx.outside + "/secret")
        #expect(throws: SafeFSError.symlink(part: "b.txt")) { try fx.writer().bringIn("b.txt") }
        #expect(fx.read(fx.work, "b.txt") == "old")
    }

    @Test func aLinkInAParentIsRefused() throws {
        let fx = try SyncFixture()
        try fx.put(fx.mac, "dir/a.txt", "mac")
        try FileManager.default.createSymbolicLink(
            atPath: fx.work + "/dir", withDestinationPath: fx.outside)

        #expect(throws: SafeFSError.symlink(part: "dir")) { try fx.writer().bringIn("dir/a.txt") }

        #expect(fx.names(fx.outside).isEmpty)
        #expect(!fx.exists(fx.base, "dir"))
    }

    @Test func aLinkSwappedIntoAParentAfterThePlanIsRefused() throws {
        let fx = try SyncFixture()
        try fx.putAll("dir/a.txt", "old")
        try fx.put(fx.mac, "dir/a.txt", "mac")
        try fx.put(fx.outside, "a.txt", "old")
        #expect(fx.plan("dir/a.txt") == .bringIn)

        try FileManager.default.moveItem(atPath: fx.work + "/dir", toPath: fx.work + "/moved")
        try FileManager.default.createSymbolicLink(
            atPath: fx.work + "/dir", withDestinationPath: fx.outside)

        #expect(throws: SafeFSError.symlink(part: "dir")) { try fx.writer().bringIn("dir/a.txt") }
        #expect(fx.read(fx.outside, "a.txt") == "old")
        #expect(fx.read(fx.base, "dir/a.txt") == "old")
    }

    @Test func aLinkSwappedIntoAParentDuringTheWriteIsNotFollowed() throws {
        let fx = try SyncFixture()
        try fx.putAll("dir/a.txt", "old")
        try fx.put(fx.mac, "dir/a.txt", "mac")
        try fx.put(fx.outside, "a.txt", "old")
        let work = fx.work
        let outside = fx.outside
        let swap = OnCall(.createTemporary) {
            _ = rename(work + "/dir", work + "/moved")
            _ = symlink(outside, work + "/dir")
        }
        var writer = try fx.writer()
        writer.workFault = swap.fault

        _ = try? writer.bringIn("dir/a.txt")

        #expect(fx.read(fx.outside, "a.txt") == "old")
        #expect(fx.names(fx.outside) == ["a.txt"])
    }

    @Test func aPathThroughGitIsRefused() throws {
        let fx = try SyncFixture()
        try fx.put(fx.mac, ".git/hooks/pre-commit", "evil")
        try fx.put(fx.mac, "sub/.GIT/config", "evil")

        #expect(throws: SafeFSError.gitFolder(path: ".git/hooks/pre-commit")) {
            try fx.writer().bringIn(".git/hooks/pre-commit")
        }
        #expect(throws: SafeFSError.gitFolder(path: "sub/.GIT/config")) {
            try fx.writer().bringIn("sub/.GIT/config")
        }
        #expect(throws: SafeFSError.gitFolder(path: ".git/hooks/pre-commit")) {
            try fx.writer().adopt(".git/hooks/pre-commit")
        }
        #expect(fx.names(fx.work).isEmpty)
        #expect(fx.names(fx.base).isEmpty)
    }

    @Test func aFolderOrAPipeAtTheTargetIsRefused() throws {
        let fx = try SyncFixture()
        try fx.put(fx.mac, "folder", "mac")
        try FileManager.default.createDirectory(
            atPath: fx.work + "/folder", withIntermediateDirectories: false)
        #expect(throws: SafeFSError.notRegular(path: "folder")) {
            try fx.writer().bringIn("folder", force: true)
        }

        try fx.put(fx.mac, "pipe", "mac")
        #expect(mkfifo(fx.work + "/pipe", 0o644) == 0)
        #expect(throws: SafeFSError.notRegular(path: "pipe")) {
            try fx.writer().bringIn("pipe", force: true)
        }

        #expect(mkfifo(fx.mac + "/macpipe", 0o644) == 0)
        #expect(throws: SafeFSError.notRegular(path: "macpipe")) {
            try fx.writer().bringIn("macpipe")
        }
        try FileManager.default.createDirectory(
            atPath: fx.mac + "/macfolder", withIntermediateDirectories: false)
        #expect(throws: SafeFSError.notRegular(path: "macfolder")) {
            try fx.writer().bringIn("macfolder")
        }
        #expect(fx.names(fx.work) == ["folder", "pipe"])
        #expect(fx.names(fx.base).isEmpty)
    }

    @Test func aDotDotOrAnAbsolutePathIsRefused() throws {
        let fx = try SyncFixture()
        try fx.put(fx.mac, "a.txt", "mac")
        for text in ["../outside/a.txt", "dir/../../a.txt", "/tmp/a.txt", fx.outside + "/a.txt"] {
            #expect(throws: SafeFSError.self) { try fx.writer().bringIn(text) }
            #expect(throws: SafeFSError.self) { try fx.writer().bringIn(text, force: true) }
        }
        #expect(fx.names(fx.outside).isEmpty)
        #expect(fx.names(fx.work).isEmpty)
    }

    @Test func aFileOver64MiBIsRefused() throws {
        let fx = try SyncFixture()
        try fx.putAll("big.bin", "old")
        let fd = Darwin.open(fx.mac + "/big.bin", O_WRONLY | O_TRUNC)
        #expect(fd >= 0)
        #expect(ftruncate(fd, off_t(MacSyncPlan.maxFileBytes + 1)) == 0)
        Darwin.close(fd)

        #expect(throws: MacSyncWriteError.tooLarge(path: "big.bin")) {
            try fx.writer().bringIn("big.bin", force: true)
        }
        #expect(fx.read(fx.work, "big.bin") == "old")
        #expect(fx.read(fx.base, "big.bin") == "old")
    }

    /// Review N2: a mode the agent sets between the check and the write is not overwritten;
    /// the step is a conflict and nothing is written.
    @Test func aModeChangeDuringTheWriteMakesItAConflict() throws {
        let fx = try SyncFixture()
        try fx.putAll("run.sh", "echo one")
        try fx.put(fx.mac, "run.sh", "echo mac")
        var writer = try fx.writer()
        let work = fx.work + "/run.sh"
        writer.beforeWorkWrite = { _ = chmod(work, 0o755) }
        #expect(try writer.bringIn("run.sh") == .conflict)
        #expect(fx.mode(fx.work, "run.sh") & 0o777 == 0o755)
        #expect(fx.read(fx.work, "run.sh") == "echo one")
        #expect(fx.read(fx.base, "run.sh") == "echo one")
    }
}
