import AviaryKit
import AviaryStorage
import Foundation
import Synchronization
import Testing

@testable import AviaryVM

/// A value behind a lock that closures can share.
private final class Locked<T: Sendable>: Sendable {
    private let mutex: Mutex<T>
    init(_ value: T) { mutex = Mutex(value) }
    func withLock<R>(_ body: (inout sending T) -> sending R) -> sending R { mutex.withLock(body) }
}

/// The pause for the reason `log`: only the log health's resume ends it.
@Suite(.timeLimit(.minutes(1))) struct LogPauseTests {
    /// A log health whose pause and resume drive the manager with the reason `log`.
    private static func health(
        _ manager: VMManager, home: URL, free: Locked<UInt64>
    ) throws -> LogHealth {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return LogHealth(
            folder: try DataFolder.open(home: home), reserveBytes: 1 << 20,
            freeSpace: { free.withLock { $0 } },
            pause: { message in _ = await manager.pauseAll(reason: .log, message: message) },
            unpause: { _ = await manager.resumeAll(reason: .log) },
            writeFailureRecord: { _ in })
    }

    /// Security negative test: a wake, freed disk space and the end of a standby leave a VM
    /// paused for the log paused; the log's own resume runs it again.
    @Test func onlyTheLogsResumeEndsALogPause() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-log-pause-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let free = Locked<UInt64>(1 << 40)
        let health = try Self.health(h.manager, home: home, free: free)
        await health.start()

        await health.writeFailed("disk I/O error")
        #expect(await h.manager.pauseReasons(of: vm.id) == [.log])
        #expect(h.driver(0).pauseCalls == 1)
        #expect(h.log.events.contains(.paused(vm.id, LogHealth.pauseMessage("disk I/O error"))))

        // A sleep and the wake after it.
        _ = await h.manager.pauseAll(reason: .sleep, message: "sleep")
        _ = await h.manager.resumeAll(reason: .sleep)
        // Freed disk space.
        _ = await h.manager.resumeAfterDiskPause()
        await health.checkDisk()
        // The end of a standby.
        #expect(try await h.manager.resumeFromStandby(vm.id) == false)
        #expect(h.driver(0).resumeCalls == 0)
        #expect(await h.manager.pauseReasons(of: vm.id) == [.log])
        #expect(await h.manager.pausedVMs == [vm.id])

        // The person's Resume with a test commit that works.
        #expect(await health.resume {} == nil)
        #expect(h.driver(0).resumeCalls == 1)
        #expect(await h.manager.pausedVMs.isEmpty)
        try await h.manager.stop(vm.id)
        await h.remove()
    }

    /// A log failure while the VM sleeps adds the reason; the wake leaves it paused.
    @Test func aLogFailureDuringSleepOutlastsTheWake() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-log-pause-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let free = Locked<UInt64>(1 << 40)
        let health = try Self.health(h.manager, home: home, free: free)
        _ = await h.manager.pauseAll(reason: .sleep, message: "sleep")
        free.withLock { $0 = 0 }
        await health.checkDisk()
        #expect(await h.manager.pauseReasons(of: vm.id) == [.sleep, .log])
        _ = await h.manager.resumeAll(reason: .sleep)
        #expect(h.driver(0).resumeCalls == 0)
        #expect(await h.manager.pauseReasons(of: vm.id) == [.log])
        try await h.manager.stop(vm.id)
        await h.remove()
    }

    /// A VM spared by the pause (its project turned `failClosed` off) runs on, and
    /// the other VMs are paused for the log.
    @Test func aSparedVMIsNotPausedForTheLog() async throws {
        let h = try Harness()
        let open = try await h.manager.start(h.request())
        let closed = try await h.manager.start(h.request())
        let change = await h.manager.pauseAll(reason: .log, message: "log", sparing: [open.id])
        #expect(change.changed == [closed.id])
        #expect(await h.manager.pauseReasons(of: open.id).isEmpty)
        #expect(await h.manager.pauseReasons(of: closed.id) == [.log])
        try await h.manager.stop(open.id)
        try await h.manager.stop(closed.id)
        await h.remove()
    }
}
