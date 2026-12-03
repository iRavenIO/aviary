import AviaryKit
import AviaryStorage
import Foundation
import Synchronization
import Testing

@testable import AviaryVM
@testable import aviaryd

// M2b task 8: `aviaryd serve` starts the sleep and disk watches and stops them at shutdown.
// The power source and the free space are fakes: no test registers for real power notices or
// reads the real disk. Every path is under the temporary folder.

private final class FakePower: PowerSource {
    let started = Mutex(0)
    let stopped = Mutex(0)
    let acknowledged = Mutex<[PowerSleepToken]>([])
    let failStart = Mutex<AviaryError?>(nil)
    private let handler = Mutex<(@Sendable (PowerEvent) -> Void)?>(nil)

    func start(_ handler: @escaping @Sendable (PowerEvent) -> Void) throws(AviaryError) {
        if let error = failStart.withLock({ $0 }) { throw error }
        started.withLock { $0 += 1 }
        self.handler.withLock { $0 = handler }
    }

    func acknowledgeSleep(_ token: PowerSleepToken) {
        acknowledged.withLock { $0.append(token) }
    }

    func stop() {
        stopped.withLock { $0 += 1 }
    }

    func send(_ event: PowerEvent) {
        handler.withLock { $0 }?(event)
    }
}

private final class WatchWorld {
    let root: URL
    let manager: VMManager
    let power = FakePower()
    let freeCalls = Shared(0)
    let free = Shared<UInt64?>(50 * 1_073_741_824)
    let lines = Shared<[String]>([])
    let changes = Shared<[Set<VMID>]>([])
    let watches: ServeWatches

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-watches-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = try DataFolder.open(home: root, storageRoot: root.path + "/data")
        let database = try AviaryDatabase(folder: folder)
        let freeCalls = freeCalls
        let free = free
        let fixedFree: @Sendable () throws(AviaryError) -> UInt64 = { () throws(AviaryError) in
            freeCalls.withLock { $0 += 1 }
            guard let value = free.withLock({ $0 }) else {
                throw AviaryError(.internal, message: "The volume cannot be read.")
            }
            return value
        }
        manager = VMManager(
            folder: folder, records: DatabaseVMRecords(database: database), freeBytes: fixedFree)
        let lines = lines
        let changes = changes
        watches = ServeWatches(
            manager: manager, power: power, freeBytes: fixedFree,
            diskInterval: .milliseconds(5),
            pauseChanged: { snapshot in changes.withLock { $0.append(snapshot.paused) } },
            log: { line in lines.withLock { $0.append(line) } })
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting.")
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

@Suite struct ServeWatchesTests {
    @Test func startRunsBothWatchesAndStopEndsThem() async throws {
        let w = try WatchWorld()
        w.watches.start()
        w.watches.start()
        try await w.waitFor {
            w.power.started.withLock { $0 } == 1 && w.freeCalls.withLock { $0 } >= 2
        }
        #expect(w.power.started.withLock { $0 } == 1)

        // A sleep notice is answered and the paused set goes to the coordinator.
        w.power.send(.willSleep(PowerSleepToken(raw: 7)))
        try await w.waitFor { !w.power.acknowledged.withLock { $0 }.isEmpty }
        #expect(w.power.acknowledged.withLock { $0 } == [PowerSleepToken(raw: 7)])
        try await w.waitFor { !w.changes.withLock { $0 }.isEmpty }
        #expect(w.changes.withLock { $0 }.allSatisfy { $0.isEmpty })

        await w.watches.stop()
        #expect(w.power.stopped.withLock { $0 } >= 1)
        let calls = w.freeCalls.withLock { $0 }
        try await Task.sleep(for: .milliseconds(30))
        #expect(w.freeCalls.withLock { $0 } == calls)
        await w.watches.stop()
    }

    @Test func anUnreadableDiskIsLoggedOnce() async throws {
        let w = try WatchWorld()
        w.free.withLock { $0 = nil }
        w.watches.start()
        try await w.waitFor { w.freeCalls.withLock { $0 } >= 4 }
        await w.watches.stop()
        let unreadable = w.lines.withLock { $0 }
            .filter { $0.contains("The volume cannot be read.") }
        #expect(unreadable.count == 1)
    }

    @Test func aSleepWatchThatCannotStartIsLoggedAndTheDiskWatchRunsOn() async throws {
        let w = try WatchWorld()
        w.power.failStart.withLock { $0 = AviaryError(.internal, message: "No power notices.") }
        w.watches.start()
        try await w.waitFor {
            w.lines.withLock { $0 }.contains { $0.contains("No power notices.") }
        }
        let before = w.freeCalls.withLock { $0 }
        try await w.waitFor { w.freeCalls.withLock { $0 } > before + 1 }
        await w.watches.stop()
    }

    @Test func aWatchStoppedBeforeItStartedNeverStarts() async throws {
        let w = try WatchWorld()
        await w.watches.stop()
        w.watches.start()
        try await Task.sleep(for: .milliseconds(20))
        #expect(w.power.started.withLock { $0 } == 0)
        #expect(w.freeCalls.withLock { $0 } == 0)
    }

    // Review B-6: a pause or resume that lands after its limit ticks the run states.
    @Test func aLateLandingTicksTheRunStates() async throws {
        let w = try WatchWorld()
        w.watches.start()
        let manager = w.manager
        let deadline = ContinuousClock.now + .seconds(5)
        while await !manager.hasLateLandingHandler, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await manager.hasLateLandingHandler)
        let before = w.changes.withLock { $0.count }
        await manager.noteLateLanding()
        try await w.waitFor { w.changes.withLock { $0.count } > before }
        #expect(w.changes.withLock { $0 }.last == [])
        await w.watches.stop()
    }
}
