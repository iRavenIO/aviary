import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import GRDB
import Testing

@testable import AviaryChanges

// The history reads, the version diff and the run's watcher (E70, E71). Every folder is a
// temporary one; nothing reads the real `~/.aviary`.

@Suite(.serialized) struct FileHistoryServiceTests {
    private func service(_ f: ServiceFixture, helper: DiffHelper? = nil) -> FileHistoryService {
        FileHistoryService(
            data: f.data, database: f.database, helper: helper, debounce: 0.15)
    }

    private func realHelper() throws -> DiffHelper {
        try DiffHelper(
            executable: ServiceFixture.builtHelper, profile: ServiceFixture.diffProfile)
    }

    @discardableResult
    private func record(
        _ f: ServiceFixture, _ path: String, _ text: String?, run: RunID? = nil, ts: Int64 = 1,
        stored: Bool = true, hints: FileEventHints = []
    ) async throws -> FileVersionOutcome {
        let store = FileVersionStore(database: f.database, blobs: BlobStore(folder: f.data))
        guard let text else {
            return try await store.record(
                runId: run ?? f.run, path: path, ts: ts, hash: nil, size: 0, data: nil, hints: hints
            )
        }
        let bytes = Data(text.utf8)
        return try await store.record(
            runId: run ?? f.run, path: path, ts: ts, hash: ContentHash.sha256Hex(bytes),
            size: Int64(bytes.count), data: stored ? bytes : nil, hints: hints)
    }

    private func historyTmp(_ f: ServiceFixture) -> String {
        f.data.runFolder(f.run).appendingPathComponent("history-tmp").path
    }

    private func code(_ body: () async throws -> Void) async -> AviaryError.Code? {
        do {
            try await body()
            return nil
        } catch let error as AviaryError {
            return error.code
        } catch {
            return .internal
        }
    }

    // MARK: History

    @Test func historyIsOldestFirstAndFiltersByPath() async throws {
        let f = try await ServiceFixture()
        try await record(f, "a.txt", "1", ts: 10, hints: .created)
        try await record(f, "b.txt", "x", ts: 11)
        try await record(f, "a.txt", "2", ts: 12)
        try await record(f, "a.txt", nil, ts: 13)
        let s = service(f)
        let one = try await s.history(FileHistoryRequest(runId: f.run.rawValue, path: "a.txt"))
        #expect(one.versions.map(\.seq) == [1, 2, 3])
        #expect(one.versions.map(\.op) == ["create", "change", "delete"])
        #expect(one.versions.map(\.ts) == [10, 12, 13])
        #expect(one.versions.allSatisfy { $0.path == "a.txt" })
        #expect(!one.truncated)
        let all = try await s.history(FileHistoryRequest(runId: f.run.rawValue))
        #expect(all.versions.map(\.path) == ["a.txt", "b.txt", "a.txt", "a.txt"])
    }

    @Test func historyIsTruncatedAtTheReplyLimit() async throws {
        let f = try await ServiceFixture()
        let run = f.run.rawValue
        try await f.database.write { db in
            for index in 0...FileHistoryReply.maxVersions {
                try db.execute(
                    sql: """
                        INSERT INTO file_versions (runId, path, seq, ts, op, hash, size, stored)
                        VALUES (?, ?, 1, ?, 'create', NULL, 0, 0)
                        """, arguments: [run, "f\(index)", index])
            }
        }
        let reply = try await service(f).history(FileHistoryRequest(runId: run))
        #expect(reply.versions.count == FileHistoryReply.maxVersions)
        #expect(reply.truncated)
    }

    /// Security negative test: an unknown run, a malformed id and a path that is not a stored
    /// row's path give no versions, and the history of another run is never shown.
    @Test func historyOfAnotherRunAHostilePathOrAnUnknownRunShowsNothing() async throws {
        let f = try await ServiceFixture()
        try await record(f, "a.txt", "1")
        let s = service(f)
        let unknown = RunID(generator: ULIDGenerator()).rawValue
        #expect(
            await code { _ = try await s.history(FileHistoryRequest(runId: unknown)) } == .notFound)
        #expect(
            await code { _ = try await s.history(FileHistoryRequest(runId: "../../etc")) }
                == .notFound)
        for path in ["../a.txt", "/a.txt", "a.txt/../a.txt", "a\u{0}", "", "A.TXT"] {
            let reply = try await s.history(FileHistoryRequest(runId: f.run.rawValue, path: path))
            #expect(reply.versions.isEmpty, "\(path)")
        }
        // A second run's rows are not part of the first run's history.
        let other = RunID(generator: ULIDGenerator())
        try await f.database.write { [project = f.project] db in
            try db.insertRun(ServiceFixture.runRow(other, project: project))
        }
        try await record(f, "secret.txt", "s", run: other)
        let mine = try await s.history(FileHistoryRequest(runId: f.run.rawValue))
        #expect(mine.versions.map(\.path) == ["a.txt"])
        let theirs = try await s.history(FileHistoryRequest(runId: other.rawValue))
        #expect(theirs.versions.map(\.path) == ["secret.txt"])
    }

    // MARK: Diff

    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func theFirstVersionDiffsAgainstTheBaselineAndTheNextAgainstTheFirst() async throws {
        let f = try await ServiceFixture()
        f.put("a.txt", "base\n", in: f.baseline)
        try await record(f, "a.txt", "first\n", ts: 1)
        try await record(f, "a.txt", "second\n", ts: 2)
        let s = service(f, helper: try realHelper())

        let first = try await s.diff(
            FileVersionDiffRequest(runId: f.run.rawValue, path: "a.txt", seq: 1))
        let firstLines = first.hunks.flatMap(\.lines)
        #expect(firstLines.contains(DiffLine(op: .removed, text: "base\n")))
        #expect(firstLines.contains(DiffLine(op: .added, text: "first\n")))

        let second = try await s.diff(
            FileVersionDiffRequest(runId: f.run.rawValue, path: "a.txt", seq: 2))
        let secondLines = second.hunks.flatMap(\.lines)
        #expect(secondLines.contains(DiffLine(op: .removed, text: "first\n")))
        #expect(secondLines.contains(DiffLine(op: .added, text: "second\n")))
        #expect(!FileManager.default.fileExists(atPath: historyTmp(f)))
    }

    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func aDeleteShowsTheRemovedLinesAndACreateOfANewFileShowsAdded() async throws {
        let f = try await ServiceFixture()
        try await record(f, "n/new.txt", "hello\n", ts: 1)
        try await record(f, "n/new.txt", nil, ts: 2)
        let s = service(f, helper: try realHelper())
        let created = try await s.diff(
            FileVersionDiffRequest(runId: f.run.rawValue, path: "n/new.txt", seq: 1))
        #expect(created.hunks.flatMap(\.lines).contains(DiffLine(op: .added, text: "hello\n")))
        let deleted = try await s.diff(
            FileVersionDiffRequest(runId: f.run.rawValue, path: "n/new.txt", seq: 2))
        #expect(deleted.hunks.flatMap(\.lines).contains(DiffLine(op: .removed, text: "hello\n")))
        #expect(!FileManager.default.fileExists(atPath: historyTmp(f)))
    }

    @Test func aVersionWithoutKeptContentIsBinaryAndNeedsNoHelper() async throws {
        let f = try await ServiceFixture()
        try await record(f, "big.bin", "abc", ts: 1, stored: false)
        let reply = try await service(f).diff(
            FileVersionDiffRequest(runId: f.run.rawValue, path: "big.bin", seq: 1))
        #expect(reply.binary)
        #expect(reply.hunks.isEmpty)
        #expect(reply.headSize == 3)
        #expect(reply.headHash == ContentHash.sha256Hex(Data("abc".utf8)))
        #expect(!FileManager.default.fileExists(atPath: historyTmp(f)))
    }

    @Test func theTemporaryFolderIsGoneAfterAnError() async throws {
        let f = try await ServiceFixture()
        try await record(f, "a.txt", "x\n", ts: 1)
        // A helper that can't start: the diff fails after the folder was made.
        let broken = try DiffHelper(
            executable: "/nonexistent/av-diff", profile: "/nonexistent/diff.sb")
        let failure = await code {
            _ = try await service(f, helper: broken).diff(
                FileVersionDiffRequest(runId: f.run.rawValue, path: "a.txt", seq: 1))
        }
        #expect(failure == .internal)
        #expect(!FileManager.default.fileExists(atPath: historyTmp(f)))
    }

    @Test func aMissingBlobIsAnErrorAndLeavesNothingBehind() async throws {
        let f = try await ServiceFixture()
        try await record(f, "a.txt", "x\n", ts: 1)
        let blob = try BlobStore(folder: f.data).path(
            forHash: ContentHash.sha256Hex(Data("x\n".utf8)))
        try FileManager.default.removeItem(at: blob)
        let failure = await code {
            _ = try await service(f, helper: try realHelper()).diff(
                FileVersionDiffRequest(runId: f.run.rawValue, path: "a.txt", seq: 1))
        }
        #expect(failure != nil)
        #expect(!FileManager.default.fileExists(atPath: historyTmp(f)))
    }

    /// Security negative test: the path and the version of a diff request are looked up among
    /// the run's stored rows. A path that is not a row's, a version that does not exist and a
    /// run that is not the caller's are all `notFound`, and no folder is made for them.
    @Test func theDiffAnswersOnlyForStoredRows() async throws {
        let f = try await ServiceFixture()
        try await record(f, "a.txt", "x\n", ts: 1)
        let outside = f.root + "/outside.txt"
        try Data("outside".utf8).write(to: URL(fileURLWithPath: outside))
        let s = service(f, helper: ServiceFixture.helperBuilt ? try realHelper() : nil)
        let run = f.run.rawValue
        let bad: [(String, String, Int)] = [
            (run, "../outside.txt", 1), (run, "/etc/passwd", 1), (run, f.root + "/outside.txt", 1),
            (run, "a.txt/../a.txt", 1), (run, "b.txt", 1), (run, "a.txt", 0), (run, "a.txt", 2),
            (run, "a.txt", -1), (run, "a.txt", Int.max), (run, "", 1), (run, "a\u{0}", 1),
            ("../../etc", "a.txt", 1), (RunID(generator: ULIDGenerator()).rawValue, "a.txt", 1),
        ]
        for (runId, path, seq) in bad {
            let reply = await code {
                _ = try await s.diff(FileVersionDiffRequest(runId: runId, path: path, seq: seq))
            }
            #expect(reply == .notFound, "\(path) \(seq)")
        }
        #expect(!FileManager.default.fileExists(atPath: historyTmp(f)))
        #expect(try String(contentsOfFile: outside, encoding: .utf8) == "outside")
    }

    // MARK: The run's watcher

    private func share(_ f: ServiceFixture, _ vm: VMID) throws -> URL {
        let root = try f.data.shareWorkspace(vm)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.resolvingSymlinksInPath()
    }

    private func waitFor(_ seconds: Double = 8, _ check: () async throws -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if (try? await check()) == true { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return (try? await check()) == true
    }

    private func paths(_ f: ServiceFixture) async throws -> [String] {
        try await service(f).history(FileHistoryRequest(runId: f.run.rawValue)).versions.map(
            \.path)
    }

    @Test func theWatcherRecordsFilesUntilTheRunEndsAndThenNothing() async throws {
        let f = try await ServiceFixture()
        let vm = VMID(rawValue: "vm-001")
        let root = try share(f, vm)
        let projectBefore = try FileManager.default.subpathsOfDirectory(atPath: f.project)
        let s = service(f)
        #expect(s.startWatching(run: f.run, vm: vm, exclude: ["*.secret"]) == nil)
        #expect(s.watchedRuns == [f.run])

        try Data("hello\n".utf8).write(to: root.appendingPathComponent("seen.txt"))
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent(".git/config"))
        try Data("x".utf8).write(to: root.appendingPathComponent("a.secret"))
        try Data("TOKEN=1".utf8).write(to: root.appendingPathComponent(".env"))
        #expect(await waitFor { try await paths(f).contains("seen.txt") })
        try? await Task.sleep(nanoseconds: 600_000_000)
        #expect(try await paths(f) == ["seen.txt"])
        let events = try await f.database.read { [run = f.run.rawValue] db in
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM events WHERE runId = ? AND kind = 'file'",
                arguments: [run])
        }
        #expect(events == 1)

        await s.stopWatching(run: f.run)
        #expect(s.watchedRuns.isEmpty)
        try Data("late\n".utf8).write(to: root.appendingPathComponent("late.txt"))
        try? await Task.sleep(nanoseconds: 800_000_000)
        #expect(try await paths(f) == ["seen.txt"])

        // The watcher left nothing in the share or the project.
        let names = try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted()
        #expect(names == [".env", ".git", ".git/config", "a.secret", "late.txt", "seen.txt"])
        #expect(try FileManager.default.subpathsOfDirectory(atPath: f.project) == projectBefore)
        await s.stopWatching(run: f.run)
    }

    @Test func aShareThatDoesNotExistGivesANoteAndNoWatcher() async throws {
        let f = try await ServiceFixture()
        let s = service(f)
        let note = s.startWatching(run: f.run, vm: VMID(rawValue: "vm-009"), exclude: [])
        #expect(note != nil)
        #expect(s.watchedRuns.isEmpty)
        // A VM id that would leave the data folder is refused as a note too.
        let hostile = s.startWatching(run: f.run, vm: VMID(rawValue: "../../etc"), exclude: [])
        #expect(hostile != nil)
        #expect(s.watchedRuns.isEmpty)
        await s.stopWatching(run: f.run)
    }

    // M2: a bounded feed drops the rest at its limit and says so once.
    @Test func theFeedIsBoundedByCountAndBytesAndOverflowsOnce() async {
        func change(_ index: Int, bytes: Int) -> ShareChange {
            let data = Data(repeating: 0x61, count: bytes)
            return ShareChange(
                runId: RunID(generator: ULIDGenerator()), path: "f\(index)",
                file: .regular(data, hash: ContentHash.sha256Hex(data), size: Int64(bytes)),
                hints: [])
        }
        let byCount = HistoryFeed(maxChanges: 3, maxBytes: 1_000_000)
        for index in 0..<10 { byCount.offer(change(index, bytes: 1)) }
        byCount.finish()
        var kinds: [String] = []
        for await item in byCount.items {
            switch item {
            case .change: kinds.append("c")
            case .overflow: kinds.append("o")
            }
        }
        #expect(kinds == ["c", "c", "c", "o"])

        let byBytes = HistoryFeed(maxChanges: 100, maxBytes: 1_000)
        for index in 0..<10 { byBytes.offer(change(index, bytes: 400)) }
        byBytes.finish()
        var count = 0
        var overflows = 0
        for await item in byBytes.items {
            switch item {
            case .change(let taken):
                count += 1
                byBytes.consumed(taken)
            case .overflow: overflows += 1
            }
        }
        #expect(count == 2 && overflows == 1)
    }

    // M4 and L4: a stale work folder is swept, and removeHistory drops the run's versions.
    @Test func sweepRemovesAStaleWorkFolderAndRemoveHistoryDropsTheRun() async throws {
        let f = try await ServiceFixture()
        let s = service(f)
        let stale = f.data.runFolder(f.run).appendingPathComponent("history-tmp/old/a")
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try Data("copy".utf8).write(to: stale.appendingPathComponent("x"))
        s.sweepStaleWork()
        #expect(!FileManager.default.fileExists(atPath: historyTmp(f)))

        try await record(f, "a.txt", "one")
        let store = FileVersionStore(database: f.database, blobs: BlobStore(folder: f.data))
        #expect(try await store.versions(runId: f.run).count == 1)
        await s.removeHistory(run: f.run)
        #expect(try await store.versions(runId: f.run).isEmpty)
    }
}
