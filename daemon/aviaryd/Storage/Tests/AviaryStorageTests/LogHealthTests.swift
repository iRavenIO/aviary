import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryStorage

/// A value behind a lock that closures can share.
final class HealthLocked<T: Sendable>: Sendable {
    private let mutex: Mutex<T>
    init(_ value: T) { mutex = Mutex(value) }
    func withLock<R>(_ body: (inout sending T) -> sending R) -> sending R { mutex.withLock(body) }
}

/// The log's states, the reserve file and the pause.
@Suite(.timeLimit(.minutes(5))) struct LogHealthTests {
    static let reserve: UInt64 = 1 << 20

    /// A health over a fresh temporary data folder, with fakes for the disk and the VMs.
    final class Fixture: Sendable {
        let home: URL
        let folder: DataFolder
        let free = HealthLocked<UInt64>(1 << 40)
        let pauses = HealthLocked<[String]>([])
        let unpauses = HealthLocked(0)
        /// For each failure record: the reason and whether the reserve file was still there.
        let records = HealthLocked<[(String, Bool)]>([])
        let changes = HealthLocked<[LogHealthState]>([])
        let health: LogHealth

        init() throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-log-health-\(UUID().uuidString)", isDirectory: true)
            folder = try DataFolder.open(home: home)
            let folder = self.folder
            let free = self.free
            let pauses = self.pauses
            let unpauses = self.unpauses
            let records = self.records
            let changes = self.changes
            health = LogHealth(
                folder: folder, ceiling: .milliseconds(250), reserveBytes: LogHealthTests.reserve,
                freeSpace: { free.withLock { $0 } },
                pause: { message in pauses.withLock { $0.append(message) } },
                unpause: { unpauses.withLock { $0 += 1 } },
                writeFailureRecord: { reason in
                    let kept = FileManager.default.fileExists(atPath: folder.logReserve.path)
                    records.withLock { $0.append((reason, kept)) }
                },
                onChange: { state in changes.withLock { $0.append(state) } })
        }

        var reserveExists: Bool { FileManager.default.fileExists(atPath: folder.logReserve.path) }

        func remove() { try? FileManager.default.removeItem(at: home) }
    }

    @Test func theStartMakesAReserveOfRealBlocks() async throws {
        let f = try Fixture()
        await f.health.start()
        #expect(f.health.state == .healthy)
        var info = stat()
        #expect(lstat(f.folder.logReserve.path, &info) == 0)
        #expect(UInt64(info.st_size) == Self.reserve)
        #expect(UInt64(info.st_blocks) * 512 >= Self.reserve)
        #expect(info.st_mode & 0o777 == 0o600)
        // A second start keeps the file.
        await f.health.start()
        #expect(f.health.state == .healthy)
        f.remove()
    }

    @Test func aSlowCommitMakesTheLogSlowAndTheNextFastOneHealthy() throws {
        let f = try Fixture()
        f.health.commitTime(.milliseconds(300))
        #expect(f.health.state == .slow)
        f.health.commitTime(.milliseconds(400))
        #expect(f.health.state == .slow)
        f.health.commitTime(.milliseconds(10))
        #expect(f.health.state == .healthy)
        #expect(f.changes.withLock { $0 } == [.slow, .healthy])
        #expect(f.pauses.withLock { $0.isEmpty })
        f.remove()
    }

    @Test func aWriteErrorFailsTheLogPausesOnceAndWritesTheRecordInTheReserve() async throws {
        let f = try Fixture()
        await f.health.start()
        await f.health.writeFailed("disk I/O error")
        #expect(f.health.state == .failed("disk I/O error"))
        #expect(f.pauses.withLock { $0 } == [LogHealth.pauseMessage("disk I/O error")])
        let records = f.records.withLock { $0 }
        #expect(records.count == 1)
        #expect(records.first?.0 == "disk I/O error")
        // The reserve was removed before the record was written.
        #expect(records.first?.1 == false)
        #expect(!f.reserveExists)
        // A second failure pauses nothing more.
        await f.health.writeFailed("again")
        #expect(f.pauses.withLock { $0.count } == 1)
        #expect(f.records.withLock { $0.count } == 1)
        f.remove()
    }

    @Test func freeSpaceUnderTheReserveFailsTheLog() async throws {
        let f = try Fixture()
        await f.health.start()
        // Under the 2 GiB of the disk pause the log is still healthy; that pause comes
        // first and ends by itself.
        f.free.withLock { $0 = 1 << 30 }
        await f.health.checkDisk()
        #expect(f.health.state == .healthy)
        f.free.withLock { $0 = Self.reserve }
        await f.health.checkDisk()
        #expect(f.health.state == .healthy)
        #expect(f.pauses.withLock { $0.isEmpty })
        // The disk is "full": one byte under the mark.
        f.free.withLock { $0 = Self.reserve - 1 }
        await f.health.checkDisk()
        #expect(f.health.state.isFailed)
        #expect(f.pauses.withLock { $0.count } == 1)
        // The failure record is still written, in the reserve's space.
        #expect(f.records.withLock { $0.count } == 1)
        #expect(f.records.withLock { $0.first?.1 } == false)
        f.remove()
    }

    /// Security negative test: nothing but the person's Resume ends `failed`; not a fast
    /// commit and not freed space.
    @Test func onlyAResumeWithASuccessfulTestCommitEndsFailed() async throws {
        let f = try Fixture()
        await f.health.start()
        await f.health.writeFailed("flush failed")
        f.health.commitTime(.milliseconds(1))
        f.free.withLock { $0 = 1 << 40 }
        await f.health.checkDisk()
        #expect(f.health.state.isFailed)
        #expect(f.unpauses.withLock { $0 } == 0)

        // A test commit that fails keeps the log failed and the VMs paused.
        struct Refused: Error {}
        let refused = await f.health.resume { throw Refused() }
        #expect(refused != nil)
        #expect(f.health.state.isFailed)
        #expect(f.unpauses.withLock { $0 } == 0)

        // A disk that is still full keeps it failed and runs no test commit.
        f.free.withLock { $0 = 0 }
        let ran = HealthLocked(false)
        #expect(await f.health.resume { ran.withLock { $0 = true } } != nil)
        #expect(!ran.withLock { $0 })
        #expect(f.health.state.isFailed)

        f.free.withLock { $0 = 1 << 40 }
        #expect(await f.health.resume {} == nil)
        #expect(f.health.state == .healthy)
        #expect(f.unpauses.withLock { $0 } == 1)
        // The reserve is made again on recovery.
        #expect(f.reserveExists)
        // A resume of a healthy log does nothing.
        #expect(await f.health.resume {} == nil)
        #expect(f.unpauses.withLock { $0 } == 1)
        f.remove()
    }

    /// Security negative test: a failure during the resume's test commit is not lost.
    @Test func aFailureDuringTheTestCommitKeepsTheLogFailed() async throws {
        let f = try Fixture()
        await f.health.writeFailed("first")
        let health = f.health
        let answer = await health.resume { await health.writeFailed("second") }
        #expect(answer != nil)
        #expect(f.health.state.isFailed)
        #expect(f.unpauses.withLock { $0 } == 0)
        f.remove()
    }

    /// Security negative test: a symbolic link in the reserve's place is refused and its target
    /// is neither written nor removed; the log fails closed.
    @Test func aLinkInTheReservesPlaceIsRefused() async throws {
        let f = try Fixture()
        let target = f.home.appendingPathComponent("elsewhere.txt")
        try Data("keep".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(
            atPath: f.folder.logReserve.path, withDestinationPath: target.path)
        #expect(throws: AviaryError.self) { try f.folder.makeLogReserve(bytes: Self.reserve) }
        #expect(try Data(contentsOf: target) == Data("keep".utf8))
        await f.health.start()
        #expect(f.health.state.isFailed)
        // The failure released the reserve: the link is gone, its target is not.
        #expect(!f.reserveExists)
        #expect(try Data(contentsOf: target) == Data("keep".utf8))
        f.remove()
    }

    /// Security negative test: a hard link to another file in the reserve's place is refused,
    /// so the reserve never overwrites a file it does not own.
    @Test func aHardLinkInTheReservesPlaceIsRefused() throws {
        let f = try Fixture()
        let target = f.home.appendingPathComponent("other.txt")
        try Data("keep".utf8).write(to: target)
        #expect(link(target.path, f.folder.logReserve.path) == 0)
        #expect(throws: AviaryError.self) { try f.folder.makeLogReserve(bytes: Self.reserve) }
        #expect(try Data(contentsOf: target) == Data("keep".utf8))
        f.remove()
    }
}
