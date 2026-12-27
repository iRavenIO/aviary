import AviaryKit
import AviaryStorage
import AviaryTelemetry
import Darwin
import Foundation
import GRDB
import Synchronization
import Testing
import Virtualization

@testable import AviaryVM

private let gib: UInt64 = 1 << 30

/// One VM manager over a temporary data folder, a real database and the fake driver. The
/// sleep watch tests use it too, with `wrap` to put their own drivers around the fake ones.
final class Harness: Sendable {
    let home: URL
    let folder: DataFolder
    let database: AviaryDatabase
    let records: LoggingRecords
    let factory = FakeDriverFactory()
    let clock = ManualClock()
    let wall = WallClock()
    let free = FreeSpaceValue(50 * gib)
    let log = EventLog()
    let budget: MemoryBudget
    let manager: VMManager
    let sourceDisk: URL

    init(
        budgetBytes: UInt64 = 64 * gib, rosetta: VZLinuxRosettaAvailability = .installed,
        wrap: ((FakeDriverFactory) -> any VMDriverFactory)? = nil
    ) throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-vmmanager-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        folder = try DataFolder.open(home: home)
        database = try AviaryDatabase(folder: folder)
        records = LoggingRecords(database: database)
        budget = MemoryBudget(totalBytes: budgetBytes)
        // A small stand-in for a sealed image version, on the same volume, so it clones.
        let imageFolder = folder.projectImages.appendingPathComponent("img_test", isDirectory: true)
        try FileManager.default.createDirectory(at: imageFolder, withIntermediateDirectories: true)
        sourceDisk = imageFolder.appendingPathComponent("disk.raw")
        try Data(repeating: 0xA5, count: 64 * 1024).write(to: sourceDisk)
        manager = VMManager(
            folder: folder, records: records, driverFactory: wrap?(factory) ?? factory,
            config: LinuxConfig(rosettaAvailability: { rosetta }, validator: { _ in }),
            budget: budget, freeBytes: free.function, clock: clock, wallClock: wall.function,
            events: log.handler)
    }

    func request(
        role: LinuxVMRole = .run, memory: UInt64 = 2 * gib, keepVM: Bool = false,
        buildId: BuildID? = nil, diskSize: UInt64? = nil,
        share: (any VerifiedShareFolder)? = nil
    ) -> VMStartRequest {
        VMStartRequest(
            role: role, imageId: .golden(ImageID(generator: ULIDGenerator())),
            sourceDisk: sourceDisk, buildId: buildId, diskSize: diskSize, cpuCount: 2,
            memorySize: memory, keepVM: keepVM, share: share)
    }

    func row(_ id: VMID) async throws -> VM? {
        try await database.read { db in try db.vm(id: id) }
    }

    func driver(_ index: Int) -> FakeVMDriver { factory.drivers[index] }

    func remove() async {
        factory.closeAll()
        try? await database.close()
        // Sealed or read-only leftovers must not stop the removal.
        for path in (try? FileManager.default.subpathsOfDirectory(atPath: home.path)) ?? [] {
            chflags(home.appendingPathComponent(path).path, 0)
            chmod(home.appendingPathComponent(path).path, 0o700)
        }
        try? FileManager.default.removeItem(at: home)
    }
}

private func exists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

/// A share root whose check passes or fails as the test says, and counts its calls.
private final class FakeShare: VerifiedShareFolder {
    let fails: Bool
    let calls = Mutex(0)
    init(fails: Bool = false) { self.fails = fails }

    func verify() throws(AviaryError) {
        calls.withLock { $0 += 1 }
        if fails { throw AviaryError(.shareRefused, message: "the root changed") }
    }
}

@Suite(.timeLimit(.minutes(1))) struct VMManagerTests {
    // MARK: Records and stop

    @Test func everyStateChangeIsRecordedInOrder() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        #expect(
            await eventually { h.records.states(of: vm.id).contains(.running) },
            "the guest's hello makes the VM running")
        let reason = try await h.manager.stop(vm.id)
        #expect(reason == .poweredOff, "stop says the guest powered off by itself")

        #expect(h.records.states(of: vm.id) == [.booting, .booting, .running, .stopping, .stopped])
        let row = try #require(try await h.row(vm.id))
        #expect(row.state == .stopped)
        #expect(row.kind == .run)
        #expect(row.guest == .linux)
        #expect(row.startedAt != nil)
        #expect(row.stoppedAt == h.wall.now)
        #expect(row.deleteAfter == nil)
        #expect(h.log.stopReason(vm.id) == .poweredOff)
        #expect(h.driver(0).stopCalls == 0, "a guest that powers off is not forced")
        // The fake guest reads its socket on its own thread, so the check waits for it.
        #expect(await eventually { h.driver(0).fake.received == [.poweroff] })
        await h.remove()
    }

    @Test func stopForcesTheVMTenSecondsAfterAskingForPoweroff() async throws {
        let h = try Harness()
        h.factory.set(behaviour: GuestBehaviour(sayHello: true, obeyPoweroff: false))
        let vm = try await h.manager.start(h.request())
        #expect(await eventually { h.records.states(of: vm.id).contains(.running) })

        let done = Mutex(false)
        let stopping = Task {
            try await h.manager.stop(vm.id)
            done.withLock { $0 = true }
        }
        let driver = h.driver(0)
        #expect(await eventually { driver.fake.received == [.poweroff] })
        #expect(await eventually { h.clock.hasSleeper(until: .seconds(10)) })

        h.clock.advance(by: .milliseconds(9_900))
        try await Task.sleep(for: .milliseconds(100))
        #expect(driver.stopCalls == 0, "no stop() before 10 seconds")
        #expect(done.withLock { $0 } == false)

        h.clock.advance(by: .milliseconds(100))
        try await stopping.value
        #expect(driver.stopCalls == 1)
        #expect(h.log.stopReason(vm.id) == .forced)
        #expect(try await h.row(vm.id)?.state == .stopped)
        await h.remove()
    }

    /// A stop for a fault, such as a dead network gateway, is never clean,
    /// even when the guest powers off within the grace. Its fault stays readable after the VM is
    /// gone and is a line in `console.log`.
    @Test func aStopForAFaultIsNeverClean() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request(keepVM: true))
        #expect(await eventually { h.records.states(of: vm.id).contains(.running) })
        let fault = "network gateway stopped: test"

        let reason = try await h.manager.stop(vm.id, fault: fault)
        #expect(reason == .forced, "a fault stop must not read as a clean power-off")
        #expect(h.log.stopReason(vm.id) == .forced)
        #expect(vm.fault == fault, "the fault outlives the VM")
        #expect(await h.manager.fault(of: vm.id) == nil, "the manager forgets the stopped VM")
        let driver = h.driver(0)
        #expect(
            await eventually { driver.fake.received == [.poweroff] },
            "it ends as a Stop does: one poweroff")
        #expect(driver.stopCalls == 0, "the guest powered off by itself")
        let console = try String(contentsOf: vm.consoleLog, encoding: .utf8)
        #expect(console.contains("aviaryd: stopping \(vm.id.rawValue): \(fault)"))
        await h.remove()
    }

    /// A fault that comes while another stop waits out its grace joins that stop and makes it
    /// forced, though the guest then powers off by itself (item 2: a gateway death after the
    /// last network use still fails the build).
    @Test func aFaultDuringTheGraceOfAStopMakesItForced() async throws {
        let h = try Harness()
        h.factory.set(behaviour: GuestBehaviour(sayHello: true, obeyPoweroff: false))
        let vm = try await h.manager.start(h.request())
        #expect(await eventually { h.records.states(of: vm.id).contains(.running) })
        let stopping = Task { try await h.manager.stop(vm.id) }
        let driver = h.driver(0)
        #expect(await eventually { driver.fake.received == [.poweroff] })
        #expect(await eventually { h.clock.hasSleeper(until: .seconds(10)) })

        let faulted = Task { try await h.manager.stop(vm.id, fault: "network gateway stopped") }
        #expect(await eventually { await h.manager.fault(of: vm.id) != nil })
        driver.guestStops()

        #expect(try await stopping.value == .forced)
        #expect(try await faulted.value == .forced)
        #expect(driver.fake.received == [.poweroff], "no second poweroff")
        #expect(driver.stopCalls == 0, "the guest stopped by itself inside the grace")
        #expect(vm.fault == "network gateway stopped")
        await h.remove()
    }

    @Test func aFaultAfterTheVMStoppedIsNotKept() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        #expect(await eventually { h.records.states(of: vm.id).contains(.running) })
        try await h.manager.stop(vm.id)
        await #expect(throws: AviaryError.self) {
            try await h.manager.stop(vm.id, fault: "network gateway stopped")
        }
        #expect(vm.fault == nil, "nothing in a stopped VM could need the network")
        #expect(h.log.stopReason(vm.id) == .poweredOff)
        await h.remove()
    }

    @Test func onlyAFaultTurnsACleanPowerOffIntoAForcedOne() {
        #expect(VMManager.reason(.poweredOff, fault: nil) == .poweredOff)
        #expect(VMManager.reason(.poweredOff, fault: "x") == .forced)
        #expect(VMManager.reason(.guestStopped, fault: "x") == .guestStopped)
        #expect(VMManager.reason(.error("e"), fault: "x") == .error("e"))
    }

    @Test func aGuestThatNeverSaidHelloIsStoppedAtOnce() async throws {
        let h = try Harness()
        h.factory.set(behaviour: GuestBehaviour(sayHello: false, obeyPoweroff: false))
        let vm = try await h.manager.start(h.request())
        // No clock advance: the stop does not wait for a guest that cannot be asked.
        try await h.manager.stop(vm.id)
        #expect(h.driver(0).stopCalls == 1)
        #expect(h.log.stopReason(vm.id) == .forced)
        await h.remove()
    }

    /// T.7: the value of a run's request reaches the VM's configuration; a request without it
    /// gives a VM with no file system device.
    @Test(
        .enabled(
            if: VZLinuxRosettaDirectoryShare.availability == .installed,
            "Rosetta is not installed on this Mac"), arguments: [true, false])
    func theRosettaOfARequestReachesTheConfiguration(_ on: Bool) async throws {
        let h = try Harness()
        var request = h.request()
        request.rosetta = on
        let vm = try await h.manager.start(request)
        #expect(vm.configurationSummary.contains("fileSystemDevices=\(on ? 1 : 0)"))
        try await h.manager.stop(vm.id)
        await h.remove()
    }

    /// Negative: a Mac without Rosetta is refused with what to do, and no VM is left behind.
    @Test func aMacWithoutRosettaIsRefused() async throws {
        let h = try Harness(rosetta: .notInstalled)
        let told = #expect(throws: AviaryError.self) { try h.manager.checkRosetta() }
        #expect(told?.message.contains("softwareupdate --install-rosetta") == true)
        var request = h.request()
        request.rosetta = true
        await #expect(throws: AviaryError.self) { _ = try await h.manager.start(request) }
        #expect(h.factory.drivers.isEmpty)
        await h.remove()
    }

    @Test func theFolderIsGoneAfterStop() async throws {
        let h = try Harness()
        let source = try Data(contentsOf: h.sourceDisk)
        let vm = try await h.manager.start(h.request())
        let folder = try h.folder.vmFolder(vm.id)
        #expect(vm.folder == folder)
        #expect(vm.disk == folder.appendingPathComponent("disk.raw"))
        #expect(exists(vm.disk))
        #expect(exists(folder.appendingPathComponent("efi.vars")))
        #expect(exists(vm.consoleLog))
        var info = stat()
        #expect(lstat(vm.disk.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600, "a clone is 0600")

        try await h.manager.stop(vm.id)
        #expect(!exists(folder))
        #expect(try Data(contentsOf: h.sourceDisk) == source, "the image is unchanged")
        #expect(await h.manager.runningVMs.isEmpty)
        #expect(await h.budget.reservedBytes == 0)
        await h.remove()
    }

    @Test func keepVMSetsDeleteAfterAndTheSweepDeletesLater() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request(keepVM: true))
        try await h.manager.stop(vm.id)

        #expect(exists(vm.folder), "kept for inspection")
        let row = try #require(try await h.row(vm.id))
        let stoppedAt = try #require(row.stoppedAt)
        #expect(row.deleteAfter == stoppedAt + 24 * 3600 * 1_000_000)

        h.wall.advance(byMicroseconds: 24 * 3600 * 1_000_000 - 1)
        #expect(try await h.manager.deleteExpiredFolders().isEmpty)
        #expect(exists(vm.folder))
        h.wall.advance(byMicroseconds: 1)
        #expect(try await h.manager.deleteExpiredFolders() == [vm.id])
        #expect(!exists(vm.folder))
        await h.remove()
    }

    @Test func stoppingTwiceWaitsForTheSameStopAndAnUnknownIDIsRefused() async throws {
        let h = try Harness()
        h.factory.set(behaviour: GuestBehaviour(sayHello: true, obeyPoweroff: false))
        let vm = try await h.manager.start(h.request())
        #expect(await eventually { h.records.states(of: vm.id).contains(.running) })
        let first = Task { try await h.manager.stop(vm.id) }
        #expect(await eventually { h.clock.hasSleeper(until: .seconds(10)) })
        let second = Task { try await h.manager.stop(vm.id) }
        try await Task.sleep(for: .milliseconds(50))
        h.clock.advance(by: .seconds(10))
        #expect(try await first.value == .forced)
        #expect(try await second.value == .forced, "the second caller learns the same reason")
        #expect(h.driver(0).stopCalls == 1)
        // The fake guest reads its socket on its own thread, so the check waits for it.
        #expect(await eventually { h.driver(0).fake.received == [.poweroff] })
        #expect(h.records.states(of: vm.id).filter { $0 == .stopped }.count == 1)
        await #expect(throws: AviaryError.self) { try await h.manager.stop(vm.id) }
        await h.remove()
    }

    // MARK: Budget

    @Test func aSecondVMWaitsForTheBudget() async throws {
        let h = try Harness(budgetBytes: 6 * gib)
        let first = try await h.manager.start(h.request(memory: 4 * gib))
        let second = Task { try await h.manager.start(h.request(memory: 4 * gib)) }

        #expect(await eventually { await h.budget.waitingCount == 1 })
        #expect(
            h.log.events.contains(.waitingForMemory(requested: 4 * gib, available: 2 * gib)))
        #expect(h.factory.drivers.count == 1, "the second VM is not built while it waits")

        try await h.manager.stop(first.id)
        let started = try await second.value
        #expect(h.factory.drivers.count == 2)
        #expect(started.id != first.id)
        #expect(await h.budget.reservedBytes == 4 * gib)
        try await h.manager.stop(started.id)
        await h.remove()
    }

    // MARK: Disk watch

    @Test func lessThanTwoGBFreePausesRunningVMs() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        let watch = DiskWatch(manager: h.manager, freeBytes: h.free.function, clock: h.clock)

        #expect(await watch.check() == .fine)
        h.free.set(19 * gib / 10)
        #expect(await watch.check() == .paused([vm.id]))
        #expect(h.driver(0).pauseCalls == 1)
        #expect(await h.manager.pausedVMs == [vm.id])
        let paused = h.log.events.compactMap { event -> String? in
            if case .paused(let id, let message) = event, id == vm.id { return message }
            return nil
        }
        #expect(paused.count == 1)
        #expect(paused.first?.contains("1.9 GB") == true)
        #expect(paused.first?.contains(FreeSpace.whatToDelete) == true)

        // Still below the limit: nothing is paused twice.
        #expect(await watch.check() == .fine)
        #expect(h.driver(0).pauseCalls == 1)
        // Above 2 GB but below 5 GB: stays paused.
        h.free.set(3 * gib)
        #expect(await watch.check() == .fine)
        #expect(h.driver(0).resumeCalls == 0)
        // Back at 5 GB: resumes.
        h.free.set(5 * gib)
        #expect(await watch.check() == .resumed([vm.id]))
        #expect(h.driver(0).resumeCalls == 1)
        #expect(await h.manager.pausedVMs.isEmpty)
        try await h.manager.stop(vm.id)
        await h.remove()
    }

    /// A build's step clock stops while its VM is paused: the manager counts
    /// the pause time on its clock, the pause that still lasts included.
    @Test func thePauseTimeCountsOnlyWhileTheVMIsPaused() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        h.clock.advance(by: .seconds(30))
        #expect(await h.manager.pausedTime(vm.id) == .zero)
        _ = await h.manager.pauseAll(reason: "test")
        h.clock.advance(by: .seconds(100))
        #expect(await h.manager.pausedTime(vm.id) == .seconds(100))
        _ = await h.manager.resumeAfterDiskPause()
        h.clock.advance(by: .seconds(50))
        #expect(await h.manager.pausedTime(vm.id) == .seconds(100))
        _ = await h.manager.pauseAll(reason: "test")
        h.clock.advance(by: .seconds(7))
        #expect(await h.manager.pausedTime(vm.id) == .seconds(107))
        try await h.manager.stop(vm.id)
        #expect(await h.manager.pausedTime(vm.id) == .zero, "an unknown VM has none")
        await h.remove()
    }

    /// A VM carries a set of pause reasons and runs only when it is empty.
    @Test func eachPauseReasonEndsOnlyItself() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        #expect(await h.manager.pauseReasons(of: vm.id).isEmpty)
        #expect(
            await h.manager.pauseAll(reason: .sleep, message: "sleep")
                == VMPauseChange(changed: [vm.id]))
        #expect(await h.manager.pauseAll(reason: "disk").isEmpty, "already paused")
        #expect(await h.manager.pauseReasons(of: vm.id) == [.disk, .sleep])
        #expect(h.driver(0).pauseCalls == 1)

        #expect(await h.manager.resumeAll(reason: .sleep) == VMPauseChange())
        #expect(await h.manager.pausedVMs == [vm.id], "still paused for disk")
        #expect(h.driver(0).resumeCalls == 0)
        #expect(await h.manager.resumeAll(reason: .sleep) == VMPauseChange(), "nothing left")

        #expect(await h.manager.resumeAfterDiskPause() == [vm.id])
        #expect(h.driver(0).resumeCalls == 1)
        #expect(await h.manager.pauseReasons(of: vm.id).isEmpty)
        let changes = h.log.events.filter {
            switch $0 {
            case .paused, .resumed: true
            default: false
            }
        }
        #expect(changes == [.paused(vm.id, "sleep"), .resumed(vm.id)], "one event per change")
        try await h.manager.stop(vm.id)
        await h.remove()
    }

    @Test func aVMPausedForSleepIsStoppedWithoutAskingTheGuest() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        #expect(await eventually { h.records.states(of: vm.id).contains(.running) })
        _ = await h.manager.pauseAll(reason: .sleep, message: "sleep")
        try await h.manager.stop(vm.id)
        #expect(h.driver(0).stopCalls == 1)
        #expect(h.driver(0).fake.received.isEmpty, "a paused guest is not asked")
        #expect(await h.manager.pauseReasons(of: vm.id).isEmpty, "a stopped VM has none")
        await h.remove()
    }

    @Test func aPausedVMIsStoppedWithoutWaiting() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        #expect(await eventually { h.records.states(of: vm.id).contains(.running) })
        _ = await h.manager.pauseAll(reason: "test")
        try await h.manager.stop(vm.id)
        #expect(h.driver(0).stopCalls == 1)
        #expect(h.driver(0).fake.received.isEmpty, "a paused guest is not asked")
        await h.remove()
    }

    @Test func anUnreadableFreeSpaceChangesNothing() async throws {
        let h = try Harness()
        let watch = DiskWatch(
            manager: h.manager,
            freeBytes: { () throws(AviaryError) -> UInt64 in
                throw AviaryError(.internal, message: "no volume")
            }, clock: h.clock)
        #expect(await watch.check() == .unreadable("no volume"))
        await h.remove()
    }

    // MARK: Restart

    @Test func restartRecoveryStopsLeftVMsAndDeletesTheirFolders() async throws {
        let h = try Harness()
        let now = h.wall.now
        var left: [VMID] = []
        for state in [VMState.booting, .running, .stopping] {
            let vm = try await h.records.insertVM { id in
                VM(id: id, kind: .run, guest: .linux, state: state, createdAt: now)
            }
            let folder = try h.folder.vmFolder(vm.id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: folder.appendingPathComponent("disk.raw"))
            left.append(vm.id)
        }
        // A VM kept with keepVM whose 24 hours are over, and one whose are not.
        let expired = try await h.records.insertVM { id in
            VM(
                id: id, kind: .run, guest: .linux, state: .stopped, createdAt: now,
                stoppedAt: now - 2, deleteAfter: now - 1)
        }
        let kept = try await h.records.insertVM { id in
            VM(
                id: id, kind: .run, guest: .linux, state: .stopped, createdAt: now,
                stoppedAt: now, deleteAfter: now + 1_000)
        }
        for id in [expired.id, kept.id] {
            try FileManager.default.createDirectory(
                at: try h.folder.vmFolder(id), withIntermediateDirectories: true)
        }

        let recovered = try await h.manager.recoverAfterRestart()
        #expect(recovered == left)
        for id in left {
            let row = try #require(try await h.row(id))
            #expect(row.state == .stopped)
            #expect(row.stoppedAt == now)
            #expect(!exists(try h.folder.vmFolder(id)))
        }
        #expect(!exists(try h.folder.vmFolder(expired.id)))
        #expect(exists(try h.folder.vmFolder(kept.id)))
        #expect(try await h.records.vmsLeftRunning().isEmpty)
        await h.remove()
    }

    // MARK: Build VMs

    @Test func aBuildVMClonesIntoTheBuildFolderAndLeavesItThere() async throws {
        let h = try Harness()
        let build = BuildID(generator: ULIDGenerator())
        let vm = try await h.manager.start(
            h.request(role: .goldenBuild, buildId: build, diskSize: 1 << 30))
        let expected = h.folder.buildFolder(build).appendingPathComponent("disk.raw")
        #expect(vm.disk == expected)
        #expect(
            (try FileManager.default.attributesOfItem(atPath: expected.path)[.size] as? UInt64)
                == 1 << 30)
        #expect(h.driver(0).role == .goldenBuild)
        #expect(h.driver(0).fileSystemDevices == 0, "MC-2: a build VM has no share")
        #expect(h.driver(0).hasSeed == false)
        let row = try #require(try await h.row(vm.id))
        #expect(row.kind == .build)
        #expect(row.buildId == build.rawValue)

        try await h.manager.stop(vm.id)
        #expect(!exists(vm.folder))
        #expect(exists(expected), "the build seals or deletes its own disk")
        await h.remove()
    }

    @Test func aBuildVMNeedsItsBuildAndARunHasNone() async throws {
        let h = try Harness()
        await #expect(throws: AviaryError.self) {
            _ = try await h.manager.start(h.request(role: .goldenBuild))
        }
        await #expect(throws: AviaryError.self) {
            _ = try await h.manager.start(h.request(buildId: BuildID(generator: ULIDGenerator())))
        }
        #expect(h.records.writes.isEmpty)
        await h.remove()
    }

    // MARK: Failures

    @Test func aFailedStartLeavesNothingBehind() async throws {
        let h = try Harness()
        h.factory.set(failStart: true)
        let build = BuildID(generator: ULIDGenerator())
        await #expect(throws: AviaryError.self) {
            _ = try await h.manager.start(h.request(role: .goldenBuild, buildId: build))
        }
        let id = try #require(h.records.writes.first?.id)
        #expect(h.records.states(of: id) == [.booting, .stopped])
        #expect(!exists(try h.folder.vmFolder(id)))
        #expect(!exists(h.folder.buildFolder(build).appendingPathComponent("disk.raw")))
        #expect(await h.budget.reservedBytes == 0)
        #expect(await h.manager.runningVMs.isEmpty)
        await h.remove()
    }

    @Test func aRunIsRefusedBelowFiveGBFree() async throws {
        let h = try Harness()
        h.free.set(5 * gib - 1)
        await #expect(throws: AviaryError.self) { _ = try await h.manager.start(h.request()) }
        #expect(h.records.writes.isEmpty)
        #expect(h.factory.drivers.isEmpty)
        await h.remove()
    }

    @Test func aGuestThatStopsByItselfIsCleanedUp() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        h.driver(0).guestStops()
        await h.manager.waitUntilStopped(vm.id)
        #expect(h.log.stopReason(vm.id) == .guestStopped)
        #expect(try await h.row(vm.id)?.state == .stopped)
        #expect(!exists(vm.folder))
        #expect(await h.budget.reservedBytes == 0)
        #expect(h.driver(0).stopCalls == 0)
        await h.remove()
    }

    @Test func noHelloIsOnlyReportedAndTheVMKeepsRunning() async throws {
        let h = try Harness()
        h.factory.set(behaviour: GuestBehaviour(sayHello: false, obeyPoweroff: false))
        let vm = try await h.manager.start(h.request())
        // The manual clock is advanced until the report appears. On a loaded Mac the watcher
        // may start waiting on the clock only after a fixed number of advances has passed,
        // so the loop keeps advancing, with a real pause between steps, for a bounded time.
        var reported = false
        for _ in 0..<2000 where !reported {
            h.clock.advance(by: .seconds(1))
            try await Task.sleep(for: .milliseconds(5))
            reported = h.log.events.contains(.guest(vm.id, .noResponse(.noHello)))
        }
        #expect(reported)
        #expect(h.driver(0).stopCalls == 0, "no timeout ends a VM")
        #expect(await h.manager.runningVMs == [vm.id])
        #expect(try await h.row(vm.id)?.state == .booting)
        try await h.manager.stop(vm.id)
        await h.remove()
    }

    // MARK: Console and network

    @Test func consoleLinesGoToTheLogWithTimesAndToTheSink() async throws {
        let h = try Harness()
        let lines = Mutex<[ConsoleLine]>([])
        let vm = try await h.manager.start(
            h.request(keepVM: true),
            sinks: VMSinks(console: { line in lines.withLock { $0.append(line) } }))
        try h.driver(0).writeConsole("first line\r\nsecond line\nno end")
        #expect(await eventually { lines.withLock { $0.count } >= 3 })
        try await h.manager.stop(vm.id)

        let texts = lines.withLock { $0.map(\.text) }
        #expect(texts.count == 4)
        #expect(texts.first?.hasPrefix("aviaryd: \(vm.id.rawValue) VM: ") == true)
        #expect(texts.first?.contains("caching=cached synchronization=fsync") == true)
        #expect(Array(texts.dropFirst()) == ["first line", "second line", "no end"])

        let log = try String(contentsOf: vm.consoleLog, encoding: .utf8)
        let stamp = ConsoleLine.timestamp(h.wall.now)
        #expect(log.contains("\(stamp) first line\n"))
        #expect(log.contains("\(stamp) second line\n"))
        #expect(log.hasSuffix("\(stamp) no end\n"))
        await h.remove()
    }

    /// A notice of the guest channels becomes a line in the VM's console log. It goes on to the
    /// caller's notice handler, and not to the console sink, whose owner records it in its own
    /// words (a build log).
    @Test func aGuestChannelNoticeIsALineInTheConsoleLog() async throws {
        let h = try Harness()
        h.factory.set(behaviour: GuestBehaviour(cutFirstControlShort: true))
        let lines = Mutex<[String]>([])
        let notices = Mutex<[GuestChannelNotice]>([])
        let vm = try await h.manager.start(
            h.request(keepVM: true),
            sinks: VMSinks(
                console: { line in lines.withLock { $0.append(line.text) } },
                guest: GuestChannelHandlers(notice: { notice in
                    notices.withLock { $0.append(notice) }
                })))
        #expect(await eventually { notices.withLock { !$0.isEmpty } })
        try await h.manager.stop(vm.id)

        guard case .streamCutShort(.control, _)? = notices.withLock({ $0.first }) else {
            Issue.record("notices: \(notices.withLock { $0 })")
            await h.remove()
            return
        }
        let log = try String(contentsOf: vm.consoleLog, encoding: .utf8)
        let line = "aviaryd: guest channels: The connection on vsock port 1020 ended inside a frame"
        #expect(log.contains(line), "\(log)")
        #expect(!lines.withLock { $0.contains { $0.contains("guest channels") } })
        await h.remove()
    }

    @Test func aLongConsoleLineIsCut() async throws {
        let h = try Harness()
        let lines = Mutex<[ConsoleLine]>([])
        let vm = try await h.manager.start(
            h.request(), sinks: VMSinks(console: { line in lines.withLock { $0.append(line) } }))
        let long = String(repeating: "x", count: VMManager.maxConsoleLineBytes + 10)
        try h.driver(0).writeConsole(long + "\n")
        #expect(await eventually { lines.withLock { $0.count } >= 3 })
        try await h.manager.stop(vm.id)
        let got = lines.withLock { Array($0.dropFirst()) }
        #expect(got.count == 2)
        #expect(got.first?.truncated == true)
        #expect(got.first?.text.utf8.count == VMManager.maxConsoleLineBytes)
        #expect(got.last?.text == String(repeating: "x", count: 10))
        await h.remove()
    }

    @Test func theVMsNetworkIsDrained() async throws {
        let pair = try NetworkSocketPair()
        let drain = try NetworkDrain(pair: pair)
        let frame = [UInt8](repeating: 0x42, count: 1_500)
        // More than the 4 MiB receive buffer holds, so only a drain lets every send through.
        for _ in 0..<4_000 {
            var sent = -1
            for _ in 0..<1_000 {
                sent = frame.withUnsafeBytes { send(pair.vmEnd, $0.baseAddress, $0.count, 0) }
                if sent >= 0 { break }
                try await Task.sleep(for: .milliseconds(1))
            }
            #expect(sent == frame.count)
        }
        #expect(await eventually { drain.drainedCount == 4_000 })
        await drain.detach()
        #expect(await eventually { pair.hostEnd == -1 }, "the drain closes the host end")
    }

    @Test func consoleTimestampsAreRFC3339InUTC() {
        #expect(ConsoleLine.timestamp(0) == "1970-01-01T00:00:00.000000Z")
        #expect(ConsoleLine.timestamp(1_800_000_000_000_001) == "2027-01-15T08:00:00.000001Z")
        #expect(ConsoleLine.timestamp(-1) == "1969-12-31T23:59:59.999999Z")
    }
}

@Suite(.timeLimit(.minutes(1))) struct MemoryBudgetTests {
    @Test func requestsWaitFirstInFirstOut() async throws {
        let budget = MemoryBudget(totalBytes: 10)
        let first = try await budget.reserve(6)
        let order = Mutex<[String]>([])
        let big = Task {
            let r = try await budget.reserve(8)
            order.withLock { $0.append("big") }
            return r
        }
        #expect(await eventually { await budget.waitingCount == 1 })
        let small = Task {
            let r = try await budget.reserve(2)
            order.withLock { $0.append("small") }
            return r
        }
        #expect(await eventually { await budget.waitingCount == 2 })
        // 4 bytes are free, so the small request would fit, but it does not overtake.
        try await Task.sleep(for: .milliseconds(50))
        #expect(order.withLock { $0 }.isEmpty)

        await budget.release(first)
        let bigReservation = try await big.value
        let smallReservation = try await small.value
        // Both fit once the first is released and both tasks then resume at once, so the order
        // of these two appends is not the budget's. The check above shows no overtaking.
        #expect(Set(order.withLock { $0 }) == ["big", "small"])
        #expect(await budget.reservedBytes == 10)
        await budget.release(bigReservation)
        await budget.release(bigReservation)
        #expect(await budget.reservedBytes == 2, "a second release does nothing")
        await budget.release(smallReservation)
    }

    @Test func aRequestLargerThanTheBudgetIsRefused() async {
        let budget = MemoryBudget(totalBytes: 10)
        await #expect(throws: AviaryError.self) { _ = try await budget.reserve(11) }
    }

    @Test func aCancelledWaitLeavesTheQueue() async throws {
        let budget = MemoryBudget(totalBytes: 10)
        let first = try await budget.reserve(6)
        let big = Task { try await budget.reserve(8) }
        #expect(await eventually { await budget.waitingCount == 1 })
        let small = Task { try await budget.reserve(4) }
        #expect(await eventually { await budget.waitingCount == 2 })
        big.cancel()
        await #expect(throws: AviaryError.self) { _ = try await big.value }
        // With the big request gone, the small one fits next to the first.
        let reservation = try await small.value
        #expect(await budget.reservedBytes == 10)
        await budget.release(reservation)
        await budget.release(first)
    }

    @Test func theDefaultIsSeventyFivePercentOfMemory() {
        #expect(MemoryBudget(physicalMemory: 16 * gib).totalBytes == 12 * gib)
    }

    // MARK: Workspace share

    @Test func aRunWithAShareGetsItsFolderAndOneDevice() async throws {
        let h = try Harness()
        let share = FakeShare()
        let vm = try await h.manager.start(h.request(share: share))
        let folder = try #require(vm.shareFolder)
        #expect(share.calls.withLock { $0 } == 1, "verify ran once, at the start")
        #expect(folder == vm.folder.appendingPathComponent("share", isDirectory: true))
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
        #expect(h.driver(0).fileSystemDevices == 1)
        _ = try await h.manager.stop(vm.id)
        await h.remove()
    }

    @Test func aRunWithoutAShareHasNoShareFolder() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        #expect(vm.shareFolder == nil)
        #expect(!exists(vm.folder.appendingPathComponent("share")))
        #expect(h.driver(0).fileSystemDevices == 0)
        _ = try await h.manager.stop(vm.id)
        await h.remove()
    }

    @Test func aBuildVMWithAShareIsRefusedBeforeAnythingIsMade() async throws {
        let h = try Harness()
        let share = FakeShare()
        let build = h.request(
            role: .goldenBuild, buildId: BuildID(generator: ULIDGenerator()), share: share)
        do {
            _ = try await h.manager.start(build)
            Issue.record("a build VM with a share was started")
        } catch {
            #expect(error.code == .shareRefused)
        }
        #expect(share.calls.withLock { $0 } == 0)
        #expect(h.factory.drivers.isEmpty, "no VM was made")
        let running = await h.manager.runningVMs
        #expect(running.isEmpty)
        await h.remove()
    }

    /// The image session must not open the share to the VMs
    /// that build an image from a script.
    @Test(arguments: [LinuxVMRole.goldenBuild, .baseBuild])
    func aScriptBuildVMWithAShareIsStillRefused(role: LinuxVMRole) async throws {
        let h = try Harness()
        let share = FakeShare()
        let build = h.request(
            role: role, buildId: BuildID(generator: ULIDGenerator()), share: share)
        do {
            _ = try await h.manager.start(build)
            Issue.record("a \(role) VM with a share was started")
        } catch {
            #expect(error.code == .shareRefused)
        }
        #expect(share.calls.withLock { $0 } == 0)
        #expect(h.factory.drivers.isEmpty, "no VM was made")
        let vms = try FileManager.default.contentsOfDirectory(atPath: h.folder.vms.path)
        #expect(vms.isEmpty)
        await h.remove()
    }

    @Test func anImageSessionGetsAShareAndABuildRow() async throws {
        let h = try Harness()
        let share = FakeShare()
        let build = BuildID(generator: ULIDGenerator())
        let vm = try await h.manager.start(
            h.request(role: .imageSession, buildId: build, share: share))
        let folder = try #require(vm.shareFolder)
        #expect(folder == vm.folder.appendingPathComponent("share", isDirectory: true))
        #expect(share.calls.withLock { $0 } == 1, "verify ran once, at the start")
        #expect(h.driver(0).role == .imageSession)
        #expect(h.driver(0).fileSystemDevices == 1)
        #expect(h.driver(0).hasSeed == false)
        let disk = h.folder.buildFolder(build).appendingPathComponent("disk.raw")
        #expect(vm.disk == disk, "the session's disk is in the build folder")
        let row = try #require(try await h.row(vm.id))
        #expect(row.kind == .build)
        #expect(row.buildId == build.rawValue)
        try await h.manager.stop(vm.id)
        #expect(!exists(folder), "the share folder goes with the VM folder")
        await h.remove()
    }

    @Test func anImageSessionNeedsItsBuild() async throws {
        let h = try Harness()
        do {
            _ = try await h.manager.start(h.request(role: .imageSession, share: FakeShare()))
            Issue.record("an image session without a build was started")
        } catch {
            #expect(error.code == .internal)
        }
        #expect(h.factory.drivers.isEmpty)
        await h.remove()
    }

    @Test func aShareThatFailsItsCheckStopsTheStartAndLeavesNothing() async throws {
        let h = try Harness()
        do {
            _ = try await h.manager.start(h.request(share: FakeShare(fails: true)))
            Issue.record("the start went on after a failed identity check")
        } catch {
            #expect(error.code == .shareRefused)
        }
        #expect(h.factory.drivers.isEmpty, "no VM was made")
        let vms = try FileManager.default.contentsOfDirectory(atPath: h.folder.vms.path)
        #expect(vms.isEmpty, "the VM folder and its share folder are gone: \(vms)")
        await h.remove()
    }

    @Test func theShareFolderGoesWithTheVMFolder() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request(share: FakeShare()))
        let folder = try #require(vm.shareFolder)
        _ = try await h.manager.stop(vm.id)
        #expect(await eventually { !exists(folder) }, "the share folder is removed with the VM")
        await h.remove()
    }
}
