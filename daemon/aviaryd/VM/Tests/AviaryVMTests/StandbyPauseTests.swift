import AviaryKit
import AviaryTelemetry
import Foundation
import Synchronization
import Testing

@testable import AviaryVM

/// The fake driver with a resume that fails while `failing` is set.
private final class FailingResumeDriver: VMDriver {
    let inner: any VMDriver
    let failing: Mutex<Bool>
    init(inner: any VMDriver, failing: Bool) {
        self.inner = inner
        self.failing = Mutex(failing)
    }

    var connector: any GuestConnector { inner.connector }
    func start() async throws(AviaryError) { try await inner.start() }
    func stop() async throws(AviaryError) { try await inner.stop() }
    func pause() async throws(AviaryError) { try await inner.pause() }
    func resume() async throws(AviaryError) {
        if failing.withLock({ $0 }) {
            throw AviaryError(.internal, message: "The fake VM could not be resumed.")
        }
        try await inner.resume()
    }
}

private final class FailingResumeFactory: VMDriverFactory {
    let inner: FakeDriverFactory
    let made = Mutex<[FailingResumeDriver]>([])
    init(inner: FakeDriverFactory) { self.inner = inner }

    func makeDriver(
        for configuration: LinuxVMConfiguration,
        onStop: @escaping @Sendable (VMDriverStop) -> Void
    ) throws(AviaryError) -> any VMDriver {
        let driver = FailingResumeDriver(
            inner: try inner.makeDriver(for: configuration, onStop: onStop), failing: true)
        made.withLock { $0.append(driver) }
        return driver
    }
}

/// `pauseForStandby` and `resumeFromStandby` (E82, E83).
@Suite(.timeLimit(.minutes(1))) struct StandbyPauseTests {
    @Test func pausesAndResumesWithTheStandbyReason() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        try await h.manager.pauseForStandby(vm.id)
        #expect(h.driver(0).pauseCalls == 1)
        #expect(await h.manager.pauseReasons(of: vm.id) == [.standby])
        #expect(await h.manager.pausedVMs == [vm.id])
        #expect(h.log.events.contains(.paused(vm.id, VMManager.standbyMessage)))
        // A second pause changes nothing.
        try await h.manager.pauseForStandby(vm.id)
        #expect(h.driver(0).pauseCalls == 1)
        #expect(try await h.manager.resumeFromStandby(vm.id))
        #expect(h.driver(0).resumeCalls == 1)
        #expect(await h.manager.pausedVMs.isEmpty)
        // A VM not on standby: nothing to do, and it runs.
        #expect(try await h.manager.resumeFromStandby(vm.id))
        #expect(h.driver(0).resumeCalls == 1)
        try await h.manager.stop(vm.id)
        await h.remove()
    }

    /// A Mac wake ends only the sleep pause: a VM on standby stays paused.
    @Test func aMacWakeDoesNotEndAStandby() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        try await h.manager.pauseForStandby(vm.id)
        _ = await h.manager.pauseAll(reason: .sleep, message: "sleep")
        #expect(await h.manager.pauseReasons(of: vm.id) == [.standby, .sleep])
        _ = await h.manager.resumeAll(reason: .sleep)
        #expect(h.driver(0).resumeCalls == 0)
        #expect(await h.manager.pauseReasons(of: vm.id) == [.standby])
        #expect(await h.manager.pausedVMs == [vm.id])
        try await h.manager.stop(vm.id)
        await h.remove()
    }

    /// Security negative test: waking from standby removes only `standby`; a sleep pause stays
    /// and the VM is not resumed.
    @Test func aWakeFromStandbyLeavesASleepPause() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        _ = await h.manager.pauseAll(reason: .sleep, message: "sleep")
        try await h.manager.pauseForStandby(vm.id)
        #expect(try await h.manager.resumeFromStandby(vm.id) == false)
        #expect(h.driver(0).resumeCalls == 0)
        #expect(await h.manager.pauseReasons(of: vm.id) == [.sleep])
        try await h.manager.stop(vm.id)
        await h.remove()
    }

    /// Security negative test: a resume that fails throws and keeps the VM on standby.
    @Test func aFailedResumeThrowsAndKeepsTheReason() async throws {
        var made: FailingResumeFactory?
        let h = try Harness(wrap: { inner in
            let factory = FailingResumeFactory(inner: inner)
            made = factory
            return factory
        })
        let vm = try await h.manager.start(h.request())
        try await h.manager.pauseForStandby(vm.id)
        do {
            try await h.manager.resumeFromStandby(vm.id)
            Issue.record("a failed resume did not throw")
        } catch {
            #expect(error.message.contains("could not be resumed"))
        }
        #expect(await h.manager.pauseReasons(of: vm.id) == [.standby])
        #expect(await h.manager.pausedVMs == [vm.id])
        made?.made.withLock { $0 }.first?.failing.withLock { $0 = false }
        #expect(try await h.manager.resumeFromStandby(vm.id))
        try await h.manager.stop(vm.id)
        await h.remove()
    }

    @Test func anUnknownVMIsRefused() async throws {
        let h = try Harness()
        let unknown = VMID(rawValue: "vm-999")
        await #expect(throws: AviaryError.self) { try await h.manager.pauseForStandby(unknown) }
        await #expect(throws: AviaryError.self) { try await h.manager.resumeFromStandby(unknown) }
        await h.remove()
    }

    /// Review M2: every standby change gets a newer snapshot number, so the coordinator can drop
    /// a snapshot read before it.
    @Test func eachStandbyChangeGivesANewerSnapshot() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        let before = await h.manager.pauseSnapshot
        #expect(before.reasons.isEmpty)
        try await h.manager.pauseForStandby(vm.id)
        let paused = await h.manager.pauseSnapshot
        #expect(paused.generation > before.generation)
        #expect(paused.reasons == [vm.id: [.standby]])
        #expect(paused.standby == [vm.id])
        #expect(try await h.manager.resumeFromStandby(vm.id))
        let woken = await h.manager.pauseSnapshot
        #expect(woken.generation > paused.generation)
        #expect(woken.reasons.isEmpty)
        #expect(woken.paused.isEmpty)
        try await h.manager.stop(vm.id)
        await h.remove()
    }
}
