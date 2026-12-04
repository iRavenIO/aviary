import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryRuns

/// Files given to a Running run (ruling I2, amendment C34): `RunFileInbox` and the
/// coordinator's `inboxVM`. Every limit has a negative test.
@Suite struct RunFileInboxTests {
    /// A share folder in a fresh temporary folder, and a place for source files beside it.
    final class Place {
        let root: URL
        let share: URL
        let sources: URL
        var inbox: URL { share.appendingPathComponent("inbox") }

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-inbox-\(UUID().uuidString)")
            share = root.appendingPathComponent("share")
            sources = root.appendingPathComponent("sources")
            try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func source(_ name: String, bytes: Int = 4, fill: UInt8 = 65) throws -> URL {
            let url = sources.appendingPathComponent(name)
            try Data(repeating: fill, count: bytes).write(to: url)
            return url
        }

        func file(_ url: URL, name: String? = nil) throws -> RunFileInbox.File {
            RunFileInbox.File(
                name: name ?? url.lastPathComponent, handle: try FileHandle(forReadingFrom: url))
        }

        func inbox(
            _ limits: RunFileInbox.Limits = RunFileInbox.Limits(), free: UInt64 = 100 << 30
        ) -> RunFileInbox {
            RunFileInbox(share: share, limits: limits, freeBytes: { free })
        }

        func names() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? []).sorted()
        }

        /// Every file under the root other than the sources and the inbox.
        func strayFiles() -> [String] {
            let all = FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String]
            return (all ?? []).filter {
                !$0.hasPrefix("sources") && !$0.hasPrefix("share/inbox") && $0 != "share"
            }
        }
    }

    private func refused(
        _ code: AviaryError.Code, _ body: () throws(AviaryError) -> [String]
    ) {
        do {
            let paths = try body()
            Issue.record("expected \(code), got \(paths)")
        } catch {
            #expect(error.code == code, "\(error.message)")
        }
    }

    // MARK: The good path

    @Test func filesLandInTheInboxWithGuestPathsAndMode0644() throws {
        let p = try Place()
        let a = try p.source("report.pdf", bytes: 10)
        let b = try p.source("notes.txt", bytes: 3)
        let paths = try p.inbox().importFiles([try p.file(a), try p.file(b)])
        #expect(paths == ["/mnt/share/inbox/1-report.pdf", "/mnt/share/inbox/2-notes.txt"])
        #expect(p.names() == ["1-report.pdf", "2-notes.txt"])
        #expect(try Data(contentsOf: p.inbox.appendingPathComponent("1-report.pdf")).count == 10)
        var info = stat()
        #expect(lstat(p.inbox.appendingPathComponent("2-notes.txt").path, &info) == 0)
        #expect(info.st_mode & 0o7777 == 0o644)
        #expect(lstat(p.inbox.path, &info) == 0)
        #expect(info.st_mode & 0o7777 == 0o755)
        // A second call goes on with the counter and never overwrites.
        let again = try p.inbox().importFiles([try p.file(b)])
        #expect(again == ["/mnt/share/inbox/3-notes.txt"])
    }

    @Test func aTakenNameMovesTheCounterOn() throws {
        let p = try Place()
        try FileManager.default.createDirectory(at: p.inbox, withIntermediateDirectories: true)
        // The guest may have made the next name itself; it is never written over.
        try Data("guest".utf8).write(to: p.inbox.appendingPathComponent("2-a"))
        let paths = try p.inbox().importFiles([try p.file(try p.source("a"))])
        #expect(paths == ["/mnt/share/inbox/3-a"])
        #expect(
            try String(contentsOf: p.inbox.appendingPathComponent("2-a"), encoding: .utf8)
                == "guest")
    }

    // MARK: Names

    @Test func namesAreReducedAndNeverChooseAPlace() {
        #expect(RunFileInbox.cleanName("a/b/../../etc/passwd") == "passwd")
        #expect(RunFileInbox.cleanName("..") == "file")
        #expect(RunFileInbox.cleanName("../..") == "file")
        #expect(RunFileInbox.cleanName("/") == "file")
        #expect(RunFileInbox.cleanName("") == "file")
        #expect(RunFileInbox.cleanName("a\u{0}b\nc\u{7f}d\u{1b}") == "a_b_c_d_")
        #expect(RunFileInbox.cleanName("-rf") == "rf")
        #expect(RunFileInbox.cleanName("--.-x") == "x")
        #expect(RunFileInbox.cleanName(".bashrc") == "bashrc")
        #expect(RunFileInbox.cleanName("my file (1).png") == "my_file__1_.png")
        #expect(RunFileInbox.cleanName("späť.txt") == "sp__.txt")
        #expect(RunFileInbox.cleanName("$(rm -rf ~);`x`") == "__rm_-rf_____x_")
        let long = String(repeating: "x", count: 5000)
        #expect(RunFileInbox.cleanName(long).count == 100)
    }

    @Test func aHostileNameLandsInsideTheInbox() throws {
        let p = try Place()
        let src = try p.source("s")
        let names = [
            "../../escape", "/etc/passwd", "..", "", "-n", ".hidden", "a\nb",
            String(repeating: "y", count: 300),
        ]
        let paths = try p.inbox().importFiles(try names.map { try p.file(src, name: $0) })
        #expect(
            paths.allSatisfy {
                $0.hasPrefix("/mnt/share/inbox/") && !$0.dropFirst(17).contains("/")
            })
        #expect(p.names().count == names.count)
        #expect(p.names().contains("1-escape"))
        #expect(p.names().contains("3-file"))
        #expect(p.names().contains("5-n"))
        #expect(p.names().contains("6-hidden"))
        #expect(p.names().contains("7-a_b"))
        #expect(p.names().contains("8-" + String(repeating: "y", count: 100)))
        #expect(p.strayFiles().isEmpty, "\(p.strayFiles())")
    }

    // MARK: Negative tests: only regular files

    @Test func aFolderIsRefused() throws {
        let p = try Place()
        let fd = open(p.sources.path, O_RDONLY | O_DIRECTORY)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        refused(.invalidState) { () throws(AviaryError) in
            try p.inbox().importFiles([RunFileInbox.File(name: "dir", handle: handle)])
        }
        #expect(p.names().isEmpty)
    }

    @Test func aSymbolicLinkIsRefused() throws {
        let p = try Place()
        let target = try p.source("target")
        let link = p.sources.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        // A handle on the link itself (O_SYMLINK) is not a regular file.
        let fd = open(link.path, O_RDONLY | O_SYMLINK)
        #expect(fd >= 0)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        refused(.invalidState) { () throws(AviaryError) in
            try p.inbox().importFiles([RunFileInbox.File(name: "link", handle: handle)])
        }
        #expect(p.names().isEmpty)
    }

    @Test func aDeviceIsRefused() throws {
        let p = try Place()
        let handle = try #require(FileHandle(forReadingAtPath: "/dev/zero"))
        refused(.invalidState) { () throws(AviaryError) in
            try p.inbox().importFiles([RunFileInbox.File(name: "zero", handle: handle)])
        }
        #expect(p.names().isEmpty)
    }

    @Test func aPipeIsRefused() throws {
        let p = try Place()
        let pipe = Pipe()
        refused(.invalidState) { () throws(AviaryError) in
            try p.inbox().importFiles([
                RunFileInbox.File(name: "pipe", handle: pipe.fileHandleForReading)
            ])
        }
    }

    // MARK: Negative tests: counts and sizes

    @Test func moreThanTwentyFilesAreRefused() throws {
        let p = try Place()
        let src = try p.source("s")
        let files = try (0..<21).map { _ in try p.file(src) }
        refused(.capacity) { () throws(AviaryError) in try p.inbox().importFiles(files) }
        #expect(p.names().isEmpty)
        // Twenty are taken.
        #expect(try p.inbox().importFiles(Array(files.prefix(20))).count == 20)
    }

    @Test func noFileIsRefused() throws {
        let p = try Place()
        refused(.invalidState) { () throws(AviaryError) in try p.inbox().importFiles([]) }
    }

    @Test func aFileOverTheLimitIsRefused() throws {
        let p = try Place()
        var limits = RunFileInbox.Limits()
        limits.maxFileBytes = 1000
        let big = try p.source("big", bytes: 1001)
        let small = try p.source("small", bytes: 1000)
        refused(.capacity) { () throws(AviaryError) in
            try p.inbox(limits).importFiles([try! p.file(small), try! p.file(big)])
        }
        #expect(p.names().isEmpty)
        #expect(try p.inbox(limits).importFiles([try p.file(small)]).count == 1)
    }

    @Test func theDefaultLimitsAreThoseOfTheRuling() {
        let limits = RunFileInbox.Limits()
        #expect(limits.maxFiles == 20)
        #expect(limits.maxFileBytes == 100_000_000)
        #expect(limits.maxInboxBytes == 1_000_000_000)
        #expect(limits.minFreeBytes == 2 << 30)
    }

    @Test func anInboxOverItsTotalIsRefused() throws {
        let p = try Place()
        var limits = RunFileInbox.Limits()
        limits.maxInboxBytes = 1000
        try FileManager.default.createDirectory(at: p.inbox, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 600).write(to: p.inbox.appendingPathComponent("old"))
        let file = try p.source("f", bytes: 401)
        refused(.capacity) { () throws(AviaryError) in
            try p.inbox(limits).importFiles([try! p.file(file)])
        }
        #expect(p.names() == ["old"])
        let fits = try p.source("g", bytes: 400)
        #expect(try p.inbox(limits).importFiles([try p.file(fits)]).count == 1)
    }

    @Test func freeDiskBelowTheThresholdIsRefused() throws {
        let p = try Place()
        let file = try p.source("f", bytes: 100)
        let threshold = RunFileInbox.Limits().minFreeBytes
        refused(.capacity) { () throws(AviaryError) in
            try p.inbox(free: threshold + 99).importFiles([try! p.file(file)])
        }
        #expect(p.names().isEmpty)
        #expect(try p.inbox(free: threshold + 100).importFiles([try p.file(file)]).count == 1)
    }

    @Test func aFileThatGrowsWhileItIsCopiedStopsAtTheLimitAndIsRemoved() throws {
        let p = try Place()
        var limits = RunFileInbox.Limits()
        limits.maxFileBytes = 1000
        limits.chunkBytes = 100
        let url = try p.source("grows", bytes: 500)
        let handle = try FileHandle(forReadingFrom: url)
        // The size is checked first (500); then the file grows past the limit before the copy.
        let checked = try RunFileInbox.checkSource(
            RunFileInbox.File(name: "grows", handle: handle), maxBytes: limits.maxFileBytes)
        #expect(checked == 500)
        let writer = try FileHandle(forWritingTo: url)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data(repeating: 66, count: 5000))
        try writer.close()
        // The copy loop itself: reads at most limit + 1 bytes, then refuses.
        let out = open(p.sources.appendingPathComponent("out").path, O_WRONLY | O_CREAT, 0o600)
        do {
            _ = try RunFileInbox.copy(
                from: handle.fileDescriptor, to: out, limit: 1000, chunk: 100, name: "grows")
            Issue.record("the copy went past its limit")
        } catch {
            #expect(error.code == .capacity)
        }
        let written = try Data(contentsOf: p.sources.appendingPathComponent("out"))
        #expect(written.count <= 1000)
    }

    @Test func aFailedCallRemovesEveryFileItMade() throws {
        let p = try Place()
        var limits = RunFileInbox.Limits()
        limits.maxInboxBytes = 1000
        let a = try p.source("a", bytes: 300)
        let b = try p.source("b", bytes: 300)
        // b is open for writing only: its size passes the checks, its read fails in the copy.
        let handleB = try FileHandle(forWritingTo: b)
        let files = [try p.file(a), RunFileInbox.File(name: "b", handle: handleB)]
        refused(.invalidState) { () throws(AviaryError) in try p.inbox(limits).importFiles(files) }
        #expect(p.names().isEmpty)
    }

    // MARK: Negative tests: the inbox and the share

    @Test func anInboxThatIsALinkIsRefusedAndNothingIsWrittenThrough() throws {
        let p = try Place()
        let outside = p.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: p.inbox, withDestinationURL: outside)
        let src = try p.source("s")
        refused(.invalidState) { () throws(AviaryError) in
            try p.inbox().importFiles([try! p.file(src)])
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test func anInboxThatIsAFileIsRefused() throws {
        let p = try Place()
        try Data("x".utf8).write(to: p.inbox)
        let src = try p.source("s")
        refused(.invalidState) { () throws(AviaryError) in
            try p.inbox().importFiles([try! p.file(src)])
        }
    }

    @Test func anInboxReplacedByALinkAfterItWasOpenedIsNeverFollowed() throws {
        // The guest swaps `inbox` for a link once the daemon holds the folder: the daemon's
        // writes stay in the folder it opened, which the guest moved within the share.
        let p = try Place()
        let src = try p.source("s")
        _ = try p.inbox().importFiles([try p.file(src)])
        let shareFD = try RunFileInbox.openShare(p.share)
        defer { close(shareFD) }
        let inboxFD = try RunFileInbox.openInbox(in: shareFD)
        defer { close(inboxFD) }
        let outside = p.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: p.inbox, to: p.share.appendingPathComponent("moved"))
        try FileManager.default.createSymbolicLink(at: p.inbox, withDestinationURL: outside)
        var counter = 9
        let (name, out) = try RunFileInbox.create(in: inboxFD, name: "x", counter: &counter)
        close(out)
        #expect(name == "9-x")
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        #expect(
            FileManager.default.fileExists(
                atPath: p.share.appendingPathComponent("moved/9-x").path))
        // A new call sees the link and refuses.
        refused(.invalidState) { () throws(AviaryError) in
            try p.inbox().importFiles([try! p.file(src)])
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test func aLinkInTheInboxWithTheNextNameIsNotFollowed() throws {
        let p = try Place()
        try FileManager.default.createDirectory(at: p.inbox, withIntermediateDirectories: true)
        let outside = p.root.appendingPathComponent("victim")
        try Data("keep".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: p.inbox.appendingPathComponent("2-a"), withDestinationURL: outside)
        let paths = try p.inbox().importFiles([try p.file(try p.source("a"))])
        #expect(paths == ["/mnt/share/inbox/3-a"])
        #expect(try String(contentsOf: outside, encoding: .utf8) == "keep")
    }

    @Test func aShareThatIsALinkIsRefused() throws {
        let p = try Place()
        let real = p.root.appendingPathComponent("real-share")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let linked = p.root.appendingPathComponent("linked-share")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: real)
        let inbox = RunFileInbox(share: linked, freeBytes: { 100 << 30 })
        let src = try p.source("s")
        refused(.invalidState) { () throws(AviaryError) in
            try inbox.importFiles([try! p.file(src)])
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: real.path).isEmpty)
    }

    // MARK: The coordinator: only a Running run

    @Test func aRunningRunHasItsVMAndTheInboxGoesWithTheRunsEnd() async throws {
        let w = World()
        let started = try await w.startRunning()
        let vm = try await w.coordinator.inboxVM(started.runId)
        let share = w.root.appendingPathComponent("vms/\(vm.rawValue)/share")
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        let src = w.root.appendingPathComponent("src")
        try Data("x".utf8).write(to: src)
        let paths = try RunFileInbox(share: share, freeBytes: { 100 << 30 })
            .importFiles([RunFileInbox.File(name: "x", handle: try FileHandle(forReadingFrom: src))]
            )
        #expect(paths == ["/mnt/share/inbox/1-x"])
        #expect(FileManager.default.fileExists(atPath: share.appendingPathComponent("inbox").path))
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        #expect(w.log.has("workspaces.discardVM"))
        #expect(!FileManager.default.fileExists(atPath: share.appendingPathComponent("inbox").path))
        // An ended run is refused.
        do {
            _ = try await w.coordinator.inboxVM(started.runId)
            Issue.record("an ended run took files")
        } catch {
            #expect(error.code == .invalidState)
        }
    }

    @Test func anUnknownRunIsNotFound() async throws {
        let w = World()
        do {
            _ = try await w.coordinator.inboxVM(RunID(generator: ULIDGenerator()))
            Issue.record("an unknown run took files")
        } catch {
            #expect(error.code == .notFound)
        }
    }

    @Test func aStartingRunIsRefused() async throws {
        let w = World()
        w.vms.script.withLock { $0.helloAtOnce = false }
        let task = Task { try await w.startRunning() }
        while !w.log.has("channels.waitForHello") { try await Task.sleep(for: .milliseconds(5)) }
        let run = try #require(w.onlyRun)
        do {
            _ = try await w.coordinator.inboxVM(run.id)
            Issue.record("a Starting run took files")
        } catch {
            #expect(error.code == .invalidState)
        }
        try await w.coordinator.stop(run.id)
        _ = try? await task.value
    }

    @Test func aStoppingRunIsRefused() async throws {
        let w = World()
        let started = try await w.startRunning()
        w.vms.holdStop.withLock { $0 = true }
        let stop = Task { try await w.coordinator.stop(started.runId) }
        while !w.log.has("vms.stop") { try await Task.sleep(for: .milliseconds(5)) }
        do {
            _ = try await w.coordinator.inboxVM(started.runId)
            Issue.record("a stopping run took files")
        } catch {
            #expect(error.code == .invalidState)
        }
        w.vms.holdStop.withLock { $0 = false }
        _ = try? await stop.value
    }

    // MARK: Review follow-up (findings 1, 2, 4 and 5)

    /// Finding 1: sparse files the guest made, of huge logical size, never trap the sum.
    @Test func sparseGuestFilesOfHugeSizeAreRefusedWithoutAnOverflow() throws {
        let p = try Place()
        try FileManager.default.createDirectory(at: p.inbox, withIntermediateDirectories: true)
        // The largest sparse size this disk takes (APFS: about 2^54), and enough files of it
        // that their sum passes Int64.max: a plain sum would trap.
        var size: Int64 = 1 << 62
        var count = 0
        while count == 0 || Int64(count - 1) <= Int64.max / size {
            let url = p.inbox.appendingPathComponent("sparse-\(count)")
            #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
            let fd = open(url.path, O_WRONLY)
            defer { close(fd) }
            while ftruncate(fd, off_t(size)) != 0 {
                size >>= 1
                try #require(size >= 1 << 40)
            }
            count += 1
        }
        let file = try p.source("f", bytes: 4)
        refused(.capacity) { () throws(AviaryError) in
            try p.inbox().importFiles([try! p.file(file)])
        }
        #expect(p.names().count == count)
    }

    /// Finding 1: an inbox with more entries than the bound is refused, not read to its end.
    @Test func anInboxWithTooManyEntriesIsRefused() throws {
        let p = try Place()
        var limits = RunFileInbox.Limits()
        limits.maxEntries = 10
        try FileManager.default.createDirectory(at: p.inbox, withIntermediateDirectories: true)
        for index in 0..<11 {
            try Data().write(to: p.inbox.appendingPathComponent("e\(index)"))
        }
        let file = try p.source("f", bytes: 4)
        refused(.capacity) { () throws(AviaryError) in
            try p.inbox(limits).importFiles([try! p.file(file)])
        }
        #expect(p.names().count == 11)
        try FileManager.default.removeItem(at: p.inbox.appendingPathComponent("e0"))
        #expect(try p.inbox(limits).importFiles([try p.file(file)]).count == 1)
    }

    /// Finding 2: two calls at once cannot pass the inbox total together. The free-disk check
    /// waits, so without the gate both calls would measure an empty inbox before either copies.
    @Test func parallelCallsCannotPassTheInboxTotalTogether() async throws {
        let p = try Place()
        var limits = RunFileInbox.Limits()
        limits.maxInboxBytes = 1000
        let first = try p.source("a", bytes: 600)
        let second = try p.source("b", bytes: 600)
        let inbox = RunFileInbox(
            share: p.share, limits: limits,
            freeBytes: { () throws(AviaryError) -> UInt64 in
                usleep(200_000)
                return 100 << 30
            })
        let files = [try p.file(first), try p.file(second)]
        let outcomes = await withTaskGroup(of: Bool.self) { group in
            for file in files {
                group.addTask {
                    do throws(AviaryError) {
                        _ = try await inbox.importFilesDetached([file])
                        return true
                    } catch {
                        return false
                    }
                }
            }
            return await group.reduce(into: [Bool]()) { $0.append($1) }
        }
        #expect(outcomes.filter { $0 }.count == 1)
        #expect(p.names().count == 1)
    }

    /// Finding 4: a file that grows after its check, but stays under 100 MB, is copied only to
    /// the size the checks saw. The free-disk check runs between the size check and the copy.
    @Test func aFileThatGrowsAfterItsCheckIsCopiedOnlyToTheCheckedSize() throws {
        let p = try Place()
        let url = try p.source("grows", bytes: 500)
        let inbox = RunFileInbox(
            share: p.share, limits: RunFileInbox.Limits(),
            freeBytes: { () throws(AviaryError) -> UInt64 in
                if let writer = try? FileHandle(forWritingTo: url) {
                    _ = try? writer.seekToEnd()
                    try? writer.write(contentsOf: Data(repeating: 66, count: 5000))
                    try? writer.close()
                }
                return 100 << 30
            })
        refused(.capacity) { () throws(AviaryError) in
            try inbox.importFiles([try! p.file(url)])
        }
        #expect(p.names().isEmpty)
    }

    /// Finding 5: a run that ends during the copy keeps no file from the call.
    @Test func aRunThatEndsDuringTheCopyKeepsNoFile() async throws {
        let p = try Place()
        let file = try p.source("f", bytes: 4)
        try FileManager.default.createDirectory(at: p.inbox, withIntermediateDirectories: true)
        try Data().write(to: p.inbox.appendingPathComponent("old"))
        do throws(AviaryError) {
            _ = try await p.inbox().importFilesDetached(
                [try! p.file(file)],
                stillRunning: { () async throws(AviaryError) in
                    throw AviaryError(.invalidState, message: "ended")
                })
            Issue.record("an ended run took files")
        } catch {
            #expect(error.code == .invalidState)
        }
        #expect(p.names() == ["old"])
        #expect(p.strayFiles().isEmpty)
    }
}
