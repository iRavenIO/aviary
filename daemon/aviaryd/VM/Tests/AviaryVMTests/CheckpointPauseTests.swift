import AviaryKit
import AviaryTelemetry
import Foundation
import Synchronization
import Testing

@testable import AviaryVM

private let gib: UInt64 = 1 << 30

/// The fake driver with a pause that fails.
private final class FailingPauseDriver: VMDriver {
    let inner: any VMDriver
    init(inner: any VMDriver) { self.inner = inner }

    var connector: any GuestConnector { inner.connector }
    func start() async throws(AviaryError) { try await inner.start() }
    func stop() async throws(AviaryError) { try await inner.stop() }
    func resume() async throws(AviaryError) { try await inner.resume() }
    func pause() async throws(AviaryError) {
        throw AviaryError(.internal, message: "The fake VM could not be paused.")
    }
}

private final class FailingPauseFactory: VMDriverFactory {
    let inner: FakeDriverFactory
    init(inner: FakeDriverFactory) { self.inner = inner }

    func makeDriver(
        for configuration: LinuxVMConfiguration,
        onStop: @escaping @Sendable (VMDriverStop) -> Void
    ) throws(AviaryError) -> any VMDriver {
        FailingPauseDriver(inner: try inner.makeDriver(for: configuration, onStop: onStop))
    }
}

/// The fake driver with a pause that waits until the test opens its gate.
private final class HangingPauseDriver: VMDriver {
    let inner: any VMDriver
    let gate: PauseGate
    init(inner: any VMDriver, gate: PauseGate) {
        self.inner = inner
        self.gate = gate
    }

    var connector: any GuestConnector { inner.connector }
    func start() async throws(AviaryError) { try await inner.start() }
    func stop() async throws(AviaryError) { try await inner.stop() }
    func resume() async throws(AviaryError) { try await inner.resume() }
    func pause() async throws(AviaryError) {
        await gate.wait()
        try await inner.pause()
    }
}

private final class PauseGate: Sendable {
    private let state = Mutex<(open: Bool, waiters: [CheckedContinuation<Void, Never>])>(
        (false, []))

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = state.withLock { state -> Bool in
                if state.open { return true }
                state.waiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.open = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }
}

private final class HangingPauseFactory: VMDriverFactory {
    let inner: FakeDriverFactory
    let gate = PauseGate()
    init(inner: FakeDriverFactory) { self.inner = inner }

    func makeDriver(
        for configuration: LinuxVMConfiguration,
        onStop: @escaping @Sendable (VMDriverStop) -> Void
    ) throws(AviaryError) -> any VMDriver {
        HangingPauseDriver(
            inner: try inner.makeDriver(for: configuration, onStop: onStop), gate: gate)
    }
}

/// `pauseForCheckpoint` (M4 plan task 10b, ruling H3): the run's VM is paused for its final
/// checkpoint and nothing but its stop ends that pause.
@Suite(.timeLimit(.minutes(1))) struct CheckpointPauseTests {
    @Test func pausesTheVMAndAddsTheReason() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        try await h.manager.pauseForCheckpoint(vm.id)
        #expect(h.driver(0).pauseCalls == 1)
        #expect(await h.manager.pauseReasons(of: vm.id) == [.checkpoint])
        #expect(await h.manager.pausedVMs == [vm.id])
        #expect(h.log.events.contains(.paused(vm.id, VMManager.checkpointMessage)))
        // A second call changes nothing and does not ask the driver again.
        try await h.manager.pauseForCheckpoint(vm.id)
        #expect(h.driver(0).pauseCalls == 1)
        try await h.manager.stop(vm.id)
        #expect(h.driver(0).fake.received.isEmpty, "a paused guest is not asked to power off")
        await h.remove()
    }

    /// Security negative test: a wake and freed disk space end only their own pause, never
    /// the checkpoint's, so the agent cannot write while the workspace is cloned.
    @Test func aWakeOrFreedDiskSpaceDoesNotResumeIt() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        try await h.manager.pauseForCheckpoint(vm.id)

        #expect(await h.manager.resumeAll(reason: .sleep) == VMPauseChange())
        #expect(await h.manager.resumeAllRetrying(reason: .sleep) == VMPauseChange())
        #expect(await h.manager.resumeAfterDiskPause().isEmpty)
        let watch = DiskWatch(manager: h.manager, freeBytes: h.free.function, clock: h.clock)
        h.free.set(1 * gib)
        _ = await watch.check()
        h.free.set(50 * gib)
        _ = await watch.check()
        #expect(h.driver(0).resumeCalls == 0)
        #expect(await h.manager.pauseReasons(of: vm.id) == [.checkpoint])
        #expect(await h.manager.pausedVMs == [vm.id])
        try await h.manager.stop(vm.id)
        await h.remove()
    }

    /// A VM paused for sleep gains the reason without a new driver call, and the wake leaves
    /// it paused.
    @Test func aVMPausedForSleepStaysPausedAfterTheWake() async throws {
        let h = try Harness()
        let vm = try await h.manager.start(h.request())
        _ = await h.manager.pauseAll(reason: .sleep, message: "sleep")
        try await h.manager.pauseForCheckpoint(vm.id)
        #expect(h.driver(0).pauseCalls == 1)
        #expect(await h.manager.pauseReasons(of: vm.id) == [.sleep, .checkpoint])
        #expect(await h.manager.resumeAll(reason: .sleep) == VMPauseChange())
        #expect(h.driver(0).resumeCalls == 0)
        #expect(await h.manager.pauseReasons(of: vm.id) == [.checkpoint])
        try await h.manager.stop(vm.id)
        await h.remove()
    }

    @Test func anUnknownOrStoppedVMIsRefused() async throws {
        let h = try Harness()
        let unknown = VMID(rawValue: "vm-999")
        await #expect(throws: AviaryError.self) {
            try await h.manager.pauseForCheckpoint(unknown)
        }
        let vm = try await h.manager.start(h.request())
        try await h.manager.stop(vm.id)
        do {
            try await h.manager.pauseForCheckpoint(vm.id)
            Issue.record("a stopped VM was paused")
        } catch {
            #expect(error.code == .notFound)
            #expect(error.message.contains(vm.id.rawValue))
        }
        await h.remove()
    }

    @Test func aFailedPauseThrowsAndLeavesNoReason() async throws {
        let h = try Harness(wrap: { FailingPauseFactory(inner: $0) })
        let vm = try await h.manager.start(h.request())
        do {
            try await h.manager.pauseForCheckpoint(vm.id)
            Issue.record("a failed pause did not throw")
        } catch {
            #expect(error.message == "The fake VM could not be paused.")
        }
        #expect(await h.manager.pauseReasons(of: vm.id).isEmpty)
        #expect(h.log.events.contains(.cleanupFailed(vm.id, "The fake VM could not be paused.")))
        try await h.manager.stop(vm.id)
        await h.remove()
    }

    /// Review B-13: a pause that passes `driverCallLimit` throws and adds no reason. Then,
    /// while that call is still out, a second checkpoint pause is refused, since the call may
    /// land during the clone. When the late pause lands it is undone.
    @Test func aPausePastItsLimitThenACallStillOutAreRefused() async throws {
        var made: HangingPauseFactory?
        let h = try Harness(wrap: { inner in
            let factory = HangingPauseFactory(inner: inner)
            made = factory
            return factory
        })
        let factory = try #require(made)
        let vm = try await h.manager.start(h.request())
        let manager = h.manager
        let first = Task { () -> AviaryError? in
            do {
                try await manager.pauseForCheckpoint(vm.id)
                return nil
            } catch let error as AviaryError {
                return error
            } catch {
                return AviaryError(.internal, message: "\(error)")
            }
        }
        #expect(await eventually { h.clock.hasSleeper(until: VMManager.driverCallLimit) })
        h.clock.advance(by: VMManager.driverCallLimit)
        let late = await first.value
        #expect(late?.message.contains("within 15 seconds") == true, "\(String(describing: late))")
        #expect(await h.manager.pauseReasons(of: vm.id).isEmpty)
        #expect(await h.manager.pausedVMs.isEmpty)

        // The pause is still out: a second checkpoint pause is refused without a driver call.
        do {
            try await h.manager.pauseForCheckpoint(vm.id)
            Issue.record("a VM with a driver call still out was paused")
        } catch {
            #expect(error.code == .invalidState)
            #expect(error.message.contains("has not answered an earlier pause"))
        }
        #expect(await h.manager.pauseReasons(of: vm.id).isEmpty)
        #expect(h.driver(0).pauseCalls == 0)

        factory.gate.open()
        #expect(await eventually { h.driver(0).pauseCalls == 1 })
        #expect(await eventually { h.driver(0).resumeCalls == 1 }, "the late pause is undone")
        #expect(await h.manager.pausedVMs.isEmpty)
        try await h.manager.stop(vm.id)
        await h.remove()
    }
}
