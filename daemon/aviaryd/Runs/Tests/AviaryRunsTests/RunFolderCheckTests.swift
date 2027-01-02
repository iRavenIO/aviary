import AviaryKit
import AviaryTestSupport
import AviaryWorkspace
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// Holds a folder check until the test lets it go, as the scan of a very large folder would.
final class HeldCheck: Sendable {
    private let release = DispatchSemaphore(value: 0)
    private let state = Mutex((armed: true, arrived: false, over: false))

    var arrived: Bool { state.withLock { $0.arrived } }
    /// True once a held check went on, by `open()` or because it waited too long.
    var over: Bool { state.withLock { $0.over } }

    /// The first call waits; every later one passes.
    func pass() {
        let holds = state.withLock { s -> Bool in
            defer { s.armed = false }
            if s.armed { s.arrived = true }
            return s.armed
        }
        guard holds else { return }
        // Long, so that only a blocked coordinator ever gets to the end of it.
        _ = release.wait(timeout: .now() + 30)
        state.withLock { $0.over = true }
    }

    func open() { release.signal() }

    func untilArrived() async throws {
        while !arrived { try await Task.sleep(for: .milliseconds(5)) }
    }
}

/// The check of a folder runs beside the coordinator, so a slow one holds up no other call.
@Suite(.ownThreads) struct RunFolderCheckTests {
    @Test func otherCallsAnswerWhileAFolderIsChecked() async throws {
        let w = World()
        let first = try await w.startRunning()
        let row = try #require(w.records.run(first.runId))
        let held = HeldCheck()
        w.workspaces.openHook.withLock { $0 = { held.pass() } }
        let second = Task { try await w.coordinator.start(w.request()) }
        try await held.untilArrived()

        _ = await w.coordinator.resumeRefusals([row])
        w.agentExits()
        _ = await w.coordinator.end(of: first.runId)
        #expect(!held.over, "a call waited for the folder check")

        held.open()
        let started = try await second.value
        try await w.coordinator.stop(started.runId)
    }
}

extension RunFolderCheckTests {
    /// The check of a start that was cancelled ends, and no run comes of it.
    @Test func aCancelledStartEndsItsCheck() async throws {
        let w = World()
        let asked = Mutex(false)
        let held = HeldCheck()
        w.workspaces.openHook.withLock {
            $0 = {
                held.pass()
                asked.withLock { $0 = FolderScanStop.requested?() == true }
            }
        }
        let start = Task { try await w.coordinator.start(w.request()) }
        try await held.untilArrived()
        start.cancel()
        held.open()
        await #expect(throws: AviaryError.self) { _ = try await start.value }
        #expect(asked.withLock { $0 }, "the check was not told to stop")
        #expect(w.records.runs.isEmpty)
    }

    /// Two starts for one project in Direct mount, both waiting on their checks: one passes.
    @Test func twoStartsOfOneDirectFolderDoNotBothPass() async throws {
        let w = RunDirectMountTests.world()
        let first = HeldCheck()
        w.workspaces.openHook.withLock { $0 = { first.pass() } }
        let request = w.request()
        let one = Task { try await w.coordinator.start(request) }
        try await first.untilArrived()
        let two = Task { try await w.coordinator.start(request) }
        let second = await two.result
        first.open()
        let results = [await one.result, second]
        let started = results.compactMap { try? $0.get() }
        #expect(started.count == 1)
        for run in started { try await w.coordinator.stop(run.runId) }
    }
}
