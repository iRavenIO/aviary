import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import GRDB
import Testing

@testable import AviaryChanges

extension ChangeService {
    /// For tests: holds `key` the way a clean-up in progress holds it.
    func holdAsCleanup(_ key: String) throws(AviaryError) {
        try claim(key)
        cleaningKeys.insert(key)
    }
}

/// The review fixes of step 5c (W6-5C-FIX) at the service: history work is kept (L1), a stale
/// size is not stored (L2), a delete waits for a clean-up (L3), a stop ends the background
/// clean-ups (M2), and a clean-up that keeps failing is logged once and given up (L10).
@Suite struct RunCleanupFixTests {
    /// Review L1: the clean-up leaves `history-tmp`, where a history diff may be working.
    @Test func aCleanupKeepsHistoryWork() async throws {
        let f = try await ServiceFixture()
        try await f.changeSet([])
        f.put("u/a", "a\n", in: f.runPath("history-tmp"))
        f.put("s", "s\n", in: f.data.staging(f.run).path)
        #expect(try await f.service.cleanUp(f.run) == .cleaned)
        #expect(f.exists(f.runPath("history-tmp/u/a")))
        #expect(!f.exists(f.data.staging(f.run).path))
    }

    /// Review L3: a delete waits for a clean-up that holds the project root, then deletes.
    @Test func aDeleteWaitsForACleanup() async throws {
        let f = try await ServiceFixture()
        let service = f.service
        let run = f.run
        let (_, project) = try await service.loadRun(run)
        let key = ChangeService.rootKey(project, run: run)
        try await service.holdAsCleanup(key)
        let delete = Task { try await service.deleteRun(DeleteRunRequest(runId: run.rawValue)) }
        try await Task.sleep(for: .milliseconds(50))
        await service.releaseCleanup(key)
        let reply = try await delete.value
        #expect(reply.runId == run.rawValue)
        #expect(try await f.storedRun() == nil)
    }

    /// Security negative test (review L2): a size walked before a clean-up stored a newer size
    /// is not written over it.
    @Test func aStaleMeasureDoesNotOverwriteANewerSize() async throws {
        let f = try await ServiceFixture()
        f.put("big", String(repeating: "x", count: 64 * 1024), in: f.workspace)
        let service = f.service
        let run = f.run
        let database = f.database
        let gate = StepGate()
        await service.setMeasureHold { gate.hold() }
        let measure = Task { try await service.runDiskUse(run) }
        await gate.waitEntered()
        try await database.write { db in
            try db.setRunCleanedAt(id: run, at: 100)
            try db.setRunDiskUse(
                id: run, use: RunDiskUse(bytes: 7, apparentBytes: 7), measuredAt: 101)
        }
        gate.open()
        let reply = try await measure.value
        let stored = try await f.storedRun()
        #expect(stored?.diskBytes == 7)
        #expect(stored?.diskMeasuredAt == 101)
        #expect(reply.diskBytes == 7)
    }

    /// Review M2: once stopped, the service starts no clean-up and no measure, and a release
    /// starts no queued retry.
    @Test func aStoppedServiceStartsNoCleanup() async throws {
        let f = try await ServiceFixture()
        try await f.changeSet([])
        f.put("w", "w\n", in: f.workspace)
        let service = f.service
        let (_, project) = try await service.loadRun(f.run)
        let key = ChangeService.rootKey(project, run: f.run)
        try await service.claim(key)
        #expect(try await service.cleanUp(f.run) == .queued)
        await service.stop()
        await service.release(key)
        await service.cleanupsSettled()
        await expectAviary(.invalidState) { try await service.cleanUp(f.run) }
        #expect(await service.cleanUpReadyRuns().isEmpty)
        #expect(await service.measureUnmeasuredRuns().isEmpty)
        _ = await service.runEnded(run: f.run)
        #expect(f.exists(f.workspace + "/w"))
        let stored = try await f.storedRun()
        #expect(stored?.cleanedAt == nil)
        #expect(stored?.diskMeasuredAt == nil)
    }

    /// Review M2: the start loops check for a cancel before each run.
    @Test func aCancelledSweepCleansNothing() async throws {
        let f = try await ServiceFixture()
        try await f.changeSet([])
        f.put("w", "w\n", in: f.workspace)
        let service = f.service
        let sweep = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return (await service.cleanUpReadyRuns(), await service.measureUnmeasuredRuns())
        }
        _ = await sweep.value
        #expect(f.exists(f.workspace + "/w"))
        let stored = try await f.storedRun()
        #expect(stored?.cleanedAt == nil)
        #expect(stored?.diskMeasuredAt == nil)
    }

    /// Review L10: a clean-up that fails is logged once per process, and after three failed
    /// attempts the start no longer tries it.
    @Test func aFailingCleanupIsLoggedOnceAndGivenUpAfterThreeTries() async throws {
        let f = try await ServiceFixture()
        f.put("w", "w\n", in: f.workspace)
        var row = Change(changesetId: "", path: "../escape", kind: .added, mode: 0o644)
        row.decision = .discarded
        try await f.changeSet([row])

        let first = await f.service.cleanUpReadyRuns()
        #expect(first.count == 1)
        #expect(FolderTrim.failedAttempts(data: f.data, run: f.run) == 1)
        #expect(await f.service.cleanUpReadyRuns().isEmpty)
        #expect(FolderTrim.failedAttempts(data: f.data, run: f.run) == 2)

        // A new process logs it once more and makes the third attempt.
        let second = f.newService()
        #expect(await second.cleanUpReadyRuns().count == 1)
        #expect(FolderTrim.failedAttempts(data: f.data, run: f.run) == 3)

        // The next process does not try it at start.
        let third = f.newService()
        #expect(await third.cleanUpReadyRuns().isEmpty)
        #expect(FolderTrim.failedAttempts(data: f.data, run: f.run) == 3)
        #expect(f.exists(f.workspace + "/w"))
    }

    /// Security negative test (review L10): a link at the failure count's name is not followed;
    /// its target is not changed.
    @Test func theFailureCountDoesNotFollowALink() async throws {
        let f = try await ServiceFixture()
        let outside = f.root + "/outside.txt"
        f.put("outside.txt", "keep\n", in: f.root)
        #expect(symlink(outside, f.runPath(FolderTrim.failuresName)) == 0)
        FolderTrim.recordFailure(data: f.data, run: f.run)
        #expect(FileManager.default.contents(atPath: outside) == Data("keep\n".utf8))
        #expect(FolderTrim.failedAttempts(data: f.data, run: f.run) == 0)
    }

    /// Security negative test (review L10): a hard link at the failure count's name is not
    /// truncated, so a file it shares with is not changed.
    @Test func theFailureCountDoesNotWriteThroughAHardLink() async throws {
        let f = try await ServiceFixture()
        let outside = f.root + "/outside.txt"
        f.put("outside.txt", "keep\n", in: f.root)
        #expect(link(outside, f.runPath(FolderTrim.failuresName)) == 0)
        FolderTrim.recordFailure(data: f.data, run: f.run)
        #expect(FileManager.default.contents(atPath: outside) == Data("keep\n".utf8))
    }
}

extension ServiceFixture {
    /// A second service on the same data folder and database, as after a daemon restart.
    func newService() -> ChangeService {
        ChangeService(
            data: data, database: database, helper: nil, forbidden: [],
            clock: { Date().epochMicroseconds }, faults: ApplyFaults())
    }
}
