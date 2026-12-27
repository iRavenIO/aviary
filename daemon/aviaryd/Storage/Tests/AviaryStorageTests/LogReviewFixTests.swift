import AviaryKit
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryStorage

/// Regression tests of the storage of the log.
@Suite(.timeLimit(.minutes(1))) struct LogReviewFixTests {
    private struct Injected: Error {}

    /// A flag closures can share.
    private final class Flag: Sendable {
        private let atomic: Atomic<Bool>
        init(_ value: Bool) { atomic = Atomic(value) }
        var value: Bool { atomic.load(ordering: .sequentiallyConsistent) }
        func set(_ value: Bool) { atomic.store(value, ordering: .sequentiallyConsistent) }
    }
    private static let runID = RunID(rawValue: "run_01JD0000000000000000000000")!

    /// Counts each point of the blob store's fault seam, and throws at one when asked.
    private final class Points: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [BlobStore.Fault] = []
        let failAt: BlobStore.Fault?
        init(failAt: BlobStore.Fault? = nil) { self.failAt = failAt }
        func hit(_ point: BlobStore.Fault) throws {
            lock.withLock { seen.append(point) }
            if point == failAt { throw Injected() }
        }
        func count(_ point: BlobStore.Fault) -> Int {
            lock.withLock { seen.filter { $0 == point }.count }
        }
        func reset() { lock.withLock { seen = [] } }
    }

    private static func store(_ home: URL, _ points: Points) throws -> BlobStore {
        BlobStore(folder: try DataFolder.open(home: home)) { try points.hit($0) }
    }

    // MARK: One flush for a batch

    /// A batch of N blobs written inside one transaction makes no `F_FULLFSYNC` of its own: N
    /// plain flushes and the transaction's one commit.
    @Test func aBatchOfBlobsMakesNoFullFlushPerBlob() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let points = Points()
        let store = try Self.store(home, points)
        let database = try AviaryDatabase(folder: store.folder)
        let refs = BlobRefs(database: database, store: store)
        let count = 40
        let hashes = try await database.write { db in
            try (0..<count).map { n in
                try refs.store(Data("body \(n)".utf8), for: Self.runID, in: db)
            }
        }
        #expect(points.count(.flush) == 0)
        #expect(points.count(.plainFlush) == count)
        #expect(points.count(.folderFlush) == count)
        for (n, hash) in hashes.enumerated() {
            #expect(try store.get(hash: hash) == Data("body \(n)".utf8))
            #expect(try await refs.referenceCount(hash) == 1)
        }
        // `put` keeps its own full flush for the callers outside a batch.
        points.reset()
        try store.put(Data("alone".utf8))
        #expect(points.count(.flush) == 1)
        #expect(points.count(.plainFlush) == 0)
        try await database.close()
    }

    /// Security negative: a blob whose flush fails throws out of the transaction, so the
    /// batch fails as a whole; no reference and no file is left.
    @Test func aFailedBlobFlushFailsTheBatchTransaction() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let points = Points(failAt: .plainFlush)
        let store = try Self.store(home, points)
        let database = try AviaryDatabase(folder: store.folder)
        let refs = BlobRefs(database: database, store: store)
        await #expect(throws: AviaryError.self) {
            _ = try await database.write { db in
                try refs.store(Data("lost".utf8), for: Self.runID, in: db)
            }
        }
        let hash = ContentHash.sha256Hex(Data("lost".utf8))
        #expect(try !store.contains(hash: hash))
        #expect(try await refs.referenceCount(hash) == 0)
        try await database.close()
    }

    /// The files a failed transaction made are reported and removed; a blob another run
    /// already references stays.
    @Test func theBlobsOfAFailedTransactionAreRemoved() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = try Self.store(home, Points())
        let database = try AviaryDatabase(folder: store.folder)
        let refs = BlobRefs(database: database, store: store)
        let other = RunID(rawValue: "run_01JD0000000000000000000001")!
        let kept = try await refs.store(Data("shared".utf8), for: other)
        let made = HealthLocked<[String]>([])
        await #expect(throws: Injected.self) {
            _ = try await database.write { db in
                for text in ["new one", "shared", "new two"] {
                    try refs.store(Data(text.utf8), for: Self.runID, in: db) { hash in
                        made.withLock { $0.append(hash) }
                    }
                }
                throw Injected()
            }
        }
        let created = made.withLock { $0 }
        #expect(created.count == 2)
        #expect(!created.contains(kept))
        let deleted = try await refs.removeUnreferenced(created + [kept])
        #expect(deleted == Set(created))
        for hash in created { #expect(try !store.contains(hash: hash)) }
        #expect(try store.contains(hash: kept))
        try await database.close()
    }

    // MARK: -

    @Test func aNewShardFolderIsFlushedInItsParent() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let points = Points()
        let store = try Self.store(home, points)
        let first = try store.put(Data("first".utf8))
        // Two new levels: blobs/<h0h1> in blobs, and blobs/<h0h1>/<h2h3> in blobs/<h0h1>.
        #expect(points.count(.parentFlush) == 2)
        points.reset()
        // A blob in the same shard makes no folder, so no parent flush.
        var same = 0
        var data = Data()
        repeat {
            same += 1
            data = Data("same \(same)".utf8)
        } while ContentHash.sha256Hex(data).prefix(4) != first.prefix(4)
        try store.put(data)
        #expect(points.count(.parentFlush) == 0)
    }

    @Test func aFailedParentFlushFailsTheWrite() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = try Self.store(home, Points(failAt: .parentFlush))
        #expect(throws: AviaryError.self) { try store.put(Data("x".utf8)) }
        #expect(try !store.contains(hash: ContentHash.sha256Hex(Data("x".utf8))))
    }

    // MARK: -

    /// A drain under another caller's steady traffic returns while that traffic still runs. The
    /// 30 s limit only catches the hang; the traffic stops only once the drain returned.
    @Test func aDrainReturnsWhileSteadyTrafficGoesOn() async throws {
        let committer = EventCommitter<Int>(
            floor: .milliseconds(1), capacity: 64,
            commit: { _ in try await Task.sleep(for: .milliseconds(2)) }, onCommitTime: { _ in })
        let stop = Flag(false)
        let flooder = Task.detached {
            var n = 0
            while !stop.value {
                n += 1
                if committer.append(n) == nil { await committer.waitForRoom() }
                await Task.yield()
            }
        }
        // Let the traffic start.
        try await Task.sleep(for: .milliseconds(50))
        let drained = Flag(false)
        let drain = Task {
            await committer.drain()
            drained.set(true)
        }
        let end = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < end, !drained.value {
            try await Task.sleep(for: .milliseconds(10))
        }
        let returned = drained.value
        let trafficRan = !stop.value
        stop.set(true)
        await flooder.value
        await drain.value
        #expect(returned && trafficRan)
    }

    // MARK: Log health

    /// A gate a fake can wait on.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let go = lock.withLock {
                    if opened { return true }
                    waiters.append(c)
                    return false
                }
                if go { c.resume() }
            }
        }
        func open() {
            let parked = lock.withLock {
                opened = true
                defer { waiters = [] }
                return waiters
            }
            for w in parked { w.resume() }
        }
    }

    private static func health(
        _ home: URL,
        free: @escaping @Sendable () throws -> UInt64 = { 1 << 40 },
        pause: @escaping @Sendable (String) async -> Void = { _ in },
        unpause: @escaping @Sendable () async -> Void = {},
        record: @escaping @Sendable (String) async throws -> Void = { _ in },
        report: @escaping @Sendable (String) -> Void = { _ in }
    ) throws -> LogHealth {
        LogHealth(
            folder: try DataFolder.open(home: home), reserveBytes: 1 << 16, freeSpace: free,
            pause: pause, unpause: unpause, writeFailureRecord: record, report: report)
    }

    /// A failure that comes while a resume's unpause is on its way ends with the VMs
    /// paused: the last call to the VM manager is a pause, and the state is `failed`.
    @Test func aFailureDuringAResumesUnpauseLeavesTheVMsPaused() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let calls = HealthLocked<[String]>([])
        let gate = Gate()
        let entered = Flag(false)
        let health = try Self.health(
            home,
            pause: { _ in calls.withLock { $0.append("pause") } },
            unpause: {
                entered.set(true)
                await gate.wait()
                calls.withLock { $0.append("unpause") }
            })
        await health.start()
        await health.writeFailed("first")
        let resume = Task { await health.resume(testCommit: {}) }
        while !entered.value {
            try await Task.sleep(for: .milliseconds(5))
        }
        let second = Task { await health.writeFailed("second") }
        while !health.state.isFailed { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        gate.open()
        _ = await resume.value
        await second.value
        #expect(health.state.isFailed)
        #expect(calls.withLock { $0.last } == "pause")
    }

    /// A resume whose unpause is queued behind a pause still running, and that a newer
    /// failure overtakes, unpauses nothing and says so.
    @Test func aResumeOvertakenByANewFailureUnpausesNothing() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let calls = HealthLocked<[String]>([])
        let gate = Gate()
        let pausing = Flag(false)
        let health = try Self.health(
            home,
            pause: { _ in
                pausing.set(true)
                await gate.wait()
                calls.withLock { $0.append("pause") }
            },
            unpause: { calls.withLock { $0.append("unpause") } })
        await health.start()
        let first = Task { await health.writeFailed("first") }
        while !pausing.value {
            try await Task.sleep(for: .milliseconds(5))
        }
        let resume = Task { await health.resume(testCommit: {}) }
        while health.state.isFailed { try await Task.sleep(for: .milliseconds(5)) }
        let second = Task { await health.writeFailed("second") }
        while !health.state.isFailed { try await Task.sleep(for: .milliseconds(5)) }
        gate.open()
        await first.value
        #expect(await resume.value == "the log failed again during the resume")
        await second.value
        #expect(calls.withLock { $0 } == ["pause", "pause"])
    }

    /// A failure record that cannot be written is reported with the reason.
    @Test func aFailureRecordThatCannotBeWrittenIsReported() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let lines = HealthLocked<[String]>([])
        let health = try Self.health(
            home, record: { _ in throw Injected() },
            report: { line in lines.withLock { $0.append(line) } })
        await health.start()
        await health.writeFailed("disk I/O error")
        let reported = lines.withLock { $0 }
        #expect(reported.count == 1)
        #expect(reported.first?.contains("disk I/O error") == true)
    }

    /// A free space that cannot be read is reported once per streak and is not plenty.
    @Test func anUnreadableFreeSpaceIsReportedOnce() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let lines = HealthLocked<[String]>([])
        let broken = Flag(true)
        let health = try Self.health(
            home,
            free: {
                if broken.value { throw Injected() }
                return 1 << 40
            },
            report: { line in lines.withLock { $0.append(line) } })
        await health.checkDisk()
        await health.checkDisk()
        #expect(health.freeSpaceUnknown)
        #expect(lines.withLock { $0.count } == 1)
        broken.set(false)
        await health.checkDisk()
        #expect(!health.freeSpaceUnknown)
        broken.set(true)
        await health.checkDisk()
        #expect(lines.withLock { $0.count } == 2)
    }
}
