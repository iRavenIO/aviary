import AviaryKit
import AviaryTelemetry
import Foundation
import Synchronization
import Testing

@testable import AviaryVM

private let gib: UInt64 = 1 << 30

// MARK: Fakes

/// A power source the test drives: it sends the events the test asks for and keeps the
/// acknowledgements.
private final class FakePowerSource: PowerSource {
    private struct State {
        var handler: (@Sendable (PowerEvent) -> Void)?
        var acknowledged: [PowerSleepToken] = []
        var stops = 0
    }

    private let state = Mutex(State())

    var acknowledged: [PowerSleepToken] { state.withLock { $0.acknowledged } }
    var stops: Int { state.withLock { $0.stops } }
    var started: Bool { state.withLock { $0.handler != nil } }

    func start(_ handler: @escaping @Sendable (PowerEvent) -> Void) throws(AviaryError) {
        state.withLock { $0.handler = handler }
    }

    func acknowledgeSleep(_ token: PowerSleepToken) {
        state.withLock { $0.acknowledged.append(token) }
    }

    func stop() {
        state.withLock {
            $0.handler = nil
            $0.stops += 1
        }
    }

    func send(_ event: PowerEvent) {
        let handler = state.withLock { $0.handler }
        handler?(event)
    }
}

/// What the pause, or the resume, of one VM does.
private enum PauseBehaviour: Sendable {
    case normal
    case fail
    /// Waits until the test opens the gate.
    case hang
    /// The pause works; the first `n` resumes fail.
    case resumeFails(Int)
    /// The pause works; the resume waits until the test opens the gate.
    case resumeHangs
    /// The n-th pause and the n-th resume do the n-th step of their list (`.works` past the
    /// end).
    case scripted(pause: [CallStep], resume: [CallStep])
}

/// What one driver pause or resume does.
private enum CallStep: Sendable {
    case works
    case fails
    /// Waits until the test opens the gate, then works.
    case hangs
    /// Waits until the test opens the gate, then fails.
    case hangsThenFails
}

/// A gate a hanging pause waits on.
private final class Gate: Sendable {
    private let state = Mutex<(open: Bool, waiters: [CheckedContinuation<Void, Never>])>(
        (false, []))

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { state -> Bool in
                if state.open { return true }
                state.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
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

/// The fake driver, with a pause or a resume that may fail or hang.
private final class ControlledDriver: VMDriver {
    let inner: any VMDriver
    let behaviour: PauseBehaviour
    let gate: Gate
    private let resumeTries = Mutex(0)
    private let pauseTries = Mutex(0)

    /// Every resume asked of this driver, the failed ones included.
    var resumeAttempts: Int { resumeTries.withLock { $0 } }
    /// Every pause asked of this driver, the failed ones included.
    var pauseAttempts: Int { pauseTries.withLock { $0 } }

    init(inner: any VMDriver, behaviour: PauseBehaviour, gate: Gate) {
        self.inner = inner
        self.behaviour = behaviour
        self.gate = gate
    }

    var connector: any GuestConnector { inner.connector }
    func start() async throws(AviaryError) { try await inner.start() }
    func stop() async throws(AviaryError) { try await inner.stop() }
    func resume() async throws(AviaryError) {
        let attempt = resumeTries.withLock { count -> Int in
            count += 1
            return count
        }
        switch behaviour {
        case .resumeFails(let failures) where attempt <= failures:
            throw AviaryError(.internal, message: "The fake VM could not be resumed.")
        case .resumeHangs:
            await gate.wait()
        case .scripted(_, let steps):
            try await run(steps, attempt, "resumed")
        default:
            break
        }
        try await inner.resume()
    }

    private func run(
        _ steps: [CallStep], _ attempt: Int, _ verb: String
    ) async throws(AviaryError) {
        let step = attempt <= steps.count ? steps[attempt - 1] : .works
        switch step {
        case .works:
            break
        case .fails:
            throw AviaryError(.internal, message: "The fake VM could not be \(verb).")
        case .hangs:
            await gate.wait()
        case .hangsThenFails:
            await gate.wait()
            throw AviaryError(.internal, message: "The fake VM could not be \(verb).")
        }
    }

    func pause() async throws(AviaryError) {
        let attempt = pauseTries.withLock { count -> Int in
            count += 1
            return count
        }
        switch behaviour {
        case .normal, .resumeFails, .resumeHangs:
            break
        case .scripted(let steps, _):
            try await run(steps, attempt, "paused")
        case .fail:
            throw AviaryError(.internal, message: "The fake VM could not be paused.")
        case .hang:
            await gate.wait()
        }
        try await inner.pause()
    }
}

/// Gives the n-th driver the n-th pause behaviour (`.normal` past the end).
private final class ControlledFactory: VMDriverFactory {
    let inner: FakeDriverFactory
    let behaviours: [PauseBehaviour]
    let gate = Gate()
    private let made = Mutex(0)
    private let drivers = Mutex<[ControlledDriver]>([])

    func driver(_ index: Int) -> ControlledDriver { drivers.withLock { $0[index] } }

    init(inner: FakeDriverFactory, behaviours: [PauseBehaviour]) {
        self.inner = inner
        self.behaviours = behaviours
    }

    func makeDriver(
        for configuration: LinuxVMConfiguration,
        onStop: @escaping @Sendable (VMDriverStop) -> Void
    ) throws(AviaryError) -> any VMDriver {
        let index = made.withLock { count -> Int in
            defer { count += 1 }
            return count
        }
        let behaviour = index < behaviours.count ? behaviours[index] : .normal
        let driver = ControlledDriver(
            inner: try inner.makeDriver(for: configuration, onStop: onStop),
            behaviour: behaviour, gate: gate)
        drivers.withLock { $0.append(driver) }
        return driver
    }
}

private final class ReportLog: Sendable {
    private let log = Mutex<[SleepWatch.Report]>([])
    var reports: [SleepWatch.Report] { log.withLock { $0 } }
    var handler: @Sendable (SleepWatch.Report) -> Void {
        { report in self.log.withLock { $0.append(report) } }
    }
}

/// A manager with running VMs, a fake power source and a sleep watch on the manager's clock.
private struct Setup {
    let h: Harness
    let factory: ControlledFactory?
    let source = FakePowerSource()
    let reports = ReportLog()
    let watch: SleepWatch
    var vms: [VMID] = []

    init(
        vms count: Int, behaviours: [PauseBehaviour] = [],
        limit: Duration = SleepWatch.acknowledgeLimit
    ) async throws {
        var controlled: ControlledFactory?
        h = try Harness(wrap: { inner in
            let factory = ControlledFactory(inner: inner, behaviours: behaviours)
            controlled = factory
            return factory
        })
        factory = controlled
        watch = SleepWatch(
            manager: h.manager, source: source, clock: h.clock, limit: limit,
            report: reports.handler)
        for _ in 0..<count {
            let vm = try await h.manager.start(h.request(memory: 1 * gib))
            vms.append(vm.id)
        }
        for id in vms {
            let records = h.records
            _ = await eventually { records.states(of: id).contains(.running) }
        }
    }

    func stopAll() async throws {
        let running = await h.manager.runningVMs
        for id in vms where running.contains(id) {
            try await h.manager.stop(id)
        }
        await h.remove()
    }
}

private let token = PowerSleepToken(raw: 42)

/// Moves the manual clock on one second at a time until `done` holds. The steps are small and
/// the outcome does not depend on how fast the tasks run: a wait that starts late only ends
/// one step later.
private func drive(
    _ clock: ManualClock, until done: @Sendable () async -> Bool, steps: Int = 300
) async -> Bool {
    for _ in 0..<steps {
        if await done() { return true }
        clock.advance(by: .seconds(1))
        try? await Task.sleep(for: .milliseconds(2))
    }
    return await done()
}

/// Holds the value of a task once it ends, so a test can poll for it instead of waiting.
private final class Outcome<Value: Sendable>: Sendable {
    private let value = Mutex<Value?>(nil)
    var result: Value? { value.withLock { $0 } }
    var done: Bool { result != nil }
    func set(_ result: Value) { value.withLock { $0 = result } }
}

/// Counts the calls of the manager's late landing handler.
private final class Counter: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func add() { count.withLock { $0 += 1 } }
}

private func cleanupFailures(_ log: EventLog) -> [VMID: [String]] {
    var found: [VMID: [String]] = [:]
    for event in log.events {
        if case .cleanupFailed(let id, let message) = event {
            found[id, default: []].append(message)
        }
    }
    return found
}

@Suite(.serialized) struct SleepWatchTests {
    @Test func sleepPausesEveryVMAndThenAllowsTheSleep() async throws {
        let s = try await Setup(vms: 2)
        let atLimit = await s.watch.willSleep(token)
        #expect(atLimit == false)
        #expect(s.source.acknowledged == [token])
        #expect(s.h.driver(0).pauseCalls == 1)
        #expect(s.h.driver(1).pauseCalls == 1)
        #expect(await s.h.manager.pausedVMs == s.vms.sorted())
        for id in s.vms {
            #expect(await s.h.manager.pauseReasons(of: id) == [.sleep])
        }
        let messages = s.h.log.events.compactMap { event -> String? in
            if case .paused(_, let message) = event { return message }
            return nil
        }
        #expect(messages == [SleepWatch.pauseMessage, SleepWatch.pauseMessage])
        #expect(
            s.reports.reports == [
                .pausedForSleep(VMPauseChange(changed: s.vms.sorted())),
                .sleepAllowed(atLimit: false),
            ])
        try await s.stopAll()
    }

    @Test func aPauseThatHangsStillAllowsTheSleepAtTheLimit() async throws {
        // The watch limit is set under the driver limit, so the watch gives up first.
        let s = try await Setup(vms: 2, behaviours: [.hang, .normal], limit: .seconds(10))
        let sleeping = Task { await s.watch.willSleep(token) }
        // The watch waits on the clock for the limit; nothing is allowed before it.
        #expect(await eventually { s.h.clock.hasSleeper(until: .seconds(10)) })
        #expect(await eventually { s.h.driver(1).pauseCalls == 1 }, "the other VM is paused")
        #expect(s.source.acknowledged.isEmpty)
        s.h.clock.advance(by: .seconds(9))
        try await Task.sleep(for: .milliseconds(50))
        #expect(s.source.acknowledged.isEmpty, "not before the limit")
        s.h.clock.advance(by: .seconds(1))
        #expect(await sleeping.value == true)
        #expect(s.source.acknowledged == [token])
        #expect(s.reports.reports == [.sleepAllowed(atLimit: true)])

        // The hung pause ends later, within its own limit; a wake waits for it, then resumes
        // both.
        s.factory?.gate.open()
        let woke = await s.watch.didWake()
        #expect(woke.changed == s.vms.sorted())
        #expect(await s.h.manager.pausedVMs.isEmpty)
        try await s.stopAll()
    }

    // Review finding 3.1: a pause past its own limit counts as failed, and when it lands
    // later the VM is resumed.
    @Test func aPausePastTheDriverLimitFailsAndIsResumedWhenItLands() async throws {
        let s = try await Setup(vms: 1, behaviours: [.hang])
        let id = s.vms[0]
        let sleeping = Task { await s.watch.willSleep(token) }
        #expect(await eventually { s.h.clock.hasSleeper(until: VMManager.driverCallLimit) })
        s.h.clock.advance(by: VMManager.driverCallLimit)
        #expect(await sleeping.value == false, "the pauses ended at 15 seconds, before 20")
        #expect(s.source.acknowledged == [token])
        guard case .pausedForSleep(let change)? = s.reports.reports.first else {
            Issue.record("no pause report")
            return
        }
        #expect(change.changed.isEmpty)
        #expect(change.failed[id]?.contains("within 15 seconds") == true)
        #expect(cleanupFailures(s.h.log)[id]?.count == 1)
        #expect(await s.h.manager.pauseReasons(of: id).isEmpty, "it counts as running")

        // The pause lands late; the VM is meant to run, so it is resumed.
        s.factory?.gate.open()
        #expect(await eventually { s.h.driver(0).pauseCalls == 1 })
        #expect(await eventually { s.h.driver(0).resumeCalls == 1 }, "the late pause is undone")
        #expect(await s.h.manager.pausedVMs.isEmpty)
        #expect(!s.h.log.events.contains(.resumed(id)), "it was never recorded as paused")
        try await s.stopAll()
    }

    // Review finding 3.1: while one pause never returns, the other VMs are recorded as
    // paused, and a disk check and a wake still get their turn and resume them.
    @Test func aWakeAndADiskCheckGoOnWhileOnePauseNeverReturns() async throws {
        let s = try await Setup(vms: 2, behaviours: [.hang, .normal], limit: .seconds(10))
        let hung = s.vms[0]
        let other = s.vms[1]
        let disk = DiskWatch(manager: s.h.manager, freeBytes: s.h.free.function, clock: s.h.clock)
        let sleeping = Task { await s.watch.willSleep(token) }
        #expect(await eventually { s.h.driver(1).pauseCalls == 1 })
        #expect(
            await eventually { await s.h.manager.pausedVMs == [other] },
            "recorded as its own pause returns")
        s.h.clock.advance(by: .seconds(10))
        #expect(await sleeping.value == true)

        // A disk check while the pause of the first VM still hangs.
        s.h.free.set(1 * gib)
        let checked = Outcome<DiskWatch.Outcome>()
        Task { checked.set(await disk.check()) }
        try await Task.sleep(for: .milliseconds(20))
        s.h.clock.advance(by: VMManager.driverCallLimit - .seconds(10))
        #expect(await eventually { checked.done }, "the disk watch is not stuck")
        #expect(checked.result == .fine, "the other VM was paused already")
        #expect(await s.h.manager.pauseReasons(of: other) == [.disk, .sleep])
        #expect(await s.h.manager.pauseReasons(of: hung).isEmpty)

        // The wake gets its turn too; the other VM stays paused for disk.
        let woke = Outcome<VMPauseChange>()
        Task { woke.set(await s.watch.didWake()) }
        #expect(await eventually { woke.done }, "the wake is not stuck")
        #expect(woke.result == VMPauseChange())
        #expect(await s.h.manager.pauseReasons(of: other) == [.disk])

        s.h.free.set(6 * gib)
        #expect(await disk.check() == .resumed([other]))
        #expect(s.h.driver(1).resumeCalls == 1)

        // The hung pause lands at last and is undone.
        s.factory?.gate.open()
        #expect(await eventually { s.h.driver(0).resumeCalls == 1 })
        #expect(await s.h.manager.pausedVMs.isEmpty)
        try await s.stopAll()
    }

    // Review finding 3.2.
    @Test func aResumeThatFailsOnceAfterAWakeIsTriedAgain() async throws {
        let s = try await Setup(vms: 2, behaviours: [.resumeFails(1), .normal])
        _ = await s.watch.willSleep(token)
        let woke = Outcome<VMPauseChange>()
        Task { woke.set(await s.watch.didWake()) }
        #expect(await drive(s.h.clock) { woke.done })
        #expect(woke.result == VMPauseChange(changed: s.vms.sorted()))
        #expect(s.factory?.driver(0).resumeAttempts == 2)
        #expect(s.h.driver(0).resumeCalls == 1)
        #expect(await s.h.manager.pausedVMs.isEmpty)
        #expect(s.reports.reports.last == .resumedAfterWake(VMPauseChange(changed: s.vms.sorted())))
        try await s.stopAll()
    }

    // Review finding 3.2: 3 more tries, then the VM stays paused and the failure is reported.
    @Test func aResumeIsTriedThreeMoreTimesThenReported() async throws {
        let s = try await Setup(vms: 1, behaviours: [.resumeFails(10)])
        let id = s.vms[0]
        _ = await s.watch.willSleep(token)
        let woke = Outcome<VMPauseChange>()
        Task { woke.set(await s.watch.didWake()) }
        #expect(await drive(s.h.clock) { woke.done })
        #expect(woke.result?.changed == [])
        #expect(woke.result?.failed.keys.sorted() == [id])
        #expect(s.factory?.driver(0).resumeAttempts == 1 + VMManager.resumeRetries)
        #expect(await s.h.manager.pauseReasons(of: id) == [.sleep])
        try await s.stopAll()
    }

    // Review finding 3.2, the disk side.
    @Test func aDiskResumeThatFailsIsTriedAgainAndTheWatchStaysPaused() async throws {
        let s = try await Setup(vms: 1, behaviours: [.resumeFails(5)])
        let id = s.vms[0]
        let disk = DiskWatch(manager: s.h.manager, freeBytes: s.h.free.function, clock: s.h.clock)
        s.h.free.set(1 * gib)
        #expect(await disk.check() == .paused([id]))
        s.h.free.set(6 * gib)

        // Four tries fail: the watch stays paused, so the next check tries again.
        let first = Outcome<DiskWatch.Outcome>()
        Task { first.set(await disk.check()) }
        #expect(await drive(s.h.clock) { first.done })
        #expect(first.result == .fine)
        #expect(s.factory?.driver(0).resumeAttempts == 1 + VMManager.resumeRetries)
        #expect(await disk.isPaused)
        #expect(await s.h.manager.pauseReasons(of: id) == [.disk])

        // The next check: the fifth fails, the sixth works.
        let second = Outcome<DiskWatch.Outcome>()
        Task { second.set(await disk.check()) }
        #expect(await drive(s.h.clock) { second.done })
        #expect(second.result == .resumed([id]))
        #expect(s.factory?.driver(0).resumeAttempts == 6)
        #expect(await !disk.isPaused)
        #expect(await s.h.manager.pausedVMs.isEmpty)
        try await s.stopAll()
    }

    // Review finding 3.1: a resume past its limit counts as failed, the VM is not asked
    // again while it is out, and when it lands the VM is recorded as running.
    @Test func aResumePastTheDriverLimitIsRecordedWhenItLands() async throws {
        let s = try await Setup(vms: 1, behaviours: [.resumeHangs])
        let id = s.vms[0]
        _ = await s.watch.willSleep(token)
        let woke = Outcome<VMPauseChange>()
        Task { woke.set(await s.watch.didWake()) }
        #expect(await drive(s.h.clock) { woke.done })
        #expect(woke.result?.failed.keys.sorted() == [id])
        #expect(s.factory?.driver(0).resumeAttempts == 1, "not asked again while it is out")
        #expect(await s.h.manager.pauseReasons(of: id) == [.sleep])

        s.factory?.gate.open()
        #expect(await eventually { await s.h.manager.pausedVMs.isEmpty })
        #expect(s.h.log.events.contains(.resumed(id)))
        #expect(s.h.driver(0).resumeCalls == 1)
        try await s.stopAll()
    }

    @Test func aPauseThatFailsIsReportedAndTheOthersArePaused() async throws {
        let s = try await Setup(vms: 3, behaviours: [.normal, .fail, .normal])
        #expect(await s.watch.willSleep(token) == false)
        #expect(s.source.acknowledged == [token], "the sleep is allowed all the same")
        let failed = s.vms[1]
        let paused = [s.vms[0], s.vms[2]].sorted()
        #expect(await s.h.manager.pausedVMs == paused)
        #expect(await s.h.manager.pauseReasons(of: failed).isEmpty, "it runs on")
        let failures = s.h.log.events.compactMap { event -> VMID? in
            if case .cleanupFailed(let id, let message) = event,
                message.contains("could not be paused")
            {
                return id
            }
            return nil
        }
        #expect(failures == [failed])
        guard case .pausedForSleep(let change)? = s.reports.reports.first else {
            Issue.record("no pause report")
            return
        }
        #expect(change.changed == paused)
        #expect(change.failed.keys.sorted() == [failed])

        // On wake the VM that ran on is not resumed.
        let woke = await s.watch.didWake()
        #expect(woke.changed == paused)
        #expect(s.h.driver(1).resumeCalls == 0)
        try await s.stopAll()
    }

    @Test func wakeResumesAndResetsTheHeartbeat() async throws {
        let s = try await Setup(vms: 1)
        let id = s.vms[0]
        _ = await s.watch.willSleep(token)
        s.h.clock.advance(by: .seconds(100))
        let before = try #require(await s.h.manager.heartbeatAge(id))
        #expect(before >= .seconds(100))
        let woke = await s.watch.didWake()
        #expect(woke == VMPauseChange(changed: [id]))
        #expect(s.h.driver(0).resumeCalls == 1)
        #expect(await s.h.manager.heartbeatAge(id) == .zero)
        #expect(await s.h.manager.pausedVMs.isEmpty)
        #expect(s.h.log.events.contains(.resumed(id)))
        #expect(s.reports.reports.last == .resumedAfterWake(VMPauseChange(changed: [id])))
        try await s.stopAll()
    }

    @Test func aVMPausedForDiskStaysPausedAfterAWake() async throws {
        let s = try await Setup(vms: 1)
        let id = s.vms[0]
        let disk = DiskWatch(manager: s.h.manager, freeBytes: s.h.free.function, clock: s.h.clock)
        s.h.free.set(1 * gib)
        #expect(await disk.check() == .paused([id]))
        _ = await s.watch.willSleep(token)
        #expect(s.source.acknowledged == [token])
        #expect(s.h.driver(0).pauseCalls == 1, "a paused VM is not paused twice")
        #expect(await s.h.manager.pauseReasons(of: id) == [.disk, .sleep])

        #expect(await s.watch.didWake() == VMPauseChange())
        #expect(s.h.driver(0).resumeCalls == 0)
        #expect(await s.h.manager.pauseReasons(of: id) == [.disk])

        s.h.free.set(6 * gib)
        #expect(await disk.check() == .resumed([id]))
        #expect(s.h.driver(0).resumeCalls == 1)
        try await s.stopAll()
    }

    @Test func aVMPausedForSleepStaysPausedWhenTheDiskRecovers() async throws {
        let s = try await Setup(vms: 1)
        let id = s.vms[0]
        let disk = DiskWatch(manager: s.h.manager, freeBytes: s.h.free.function, clock: s.h.clock)
        _ = await s.watch.willSleep(token)
        s.h.free.set(1 * gib)
        #expect(await disk.check() == .fine, "already paused; it only gains the reason")
        #expect(await s.h.manager.pauseReasons(of: id) == [.disk, .sleep])
        s.h.free.set(6 * gib)
        #expect(await disk.check() == .fine)
        #expect(s.h.driver(0).resumeCalls == 0, "still paused for sleep")
        #expect(await s.h.manager.pauseReasons(of: id) == [.sleep])

        #expect(await s.watch.didWake() == VMPauseChange(changed: [id]))
        #expect(s.h.driver(0).resumeCalls == 1)
        #expect(s.h.driver(0).pauseCalls == 1)
        try await s.stopAll()
    }

    @Test func twoSleepsWithoutAWakePauseOnceAndAllowBoth() async throws {
        var s = try await Setup(vms: 1)
        let second = PowerSleepToken(raw: 43)
        _ = await s.watch.willSleep(token)
        // A VM started between the two sleeps is paused by the second.
        let late = try await s.h.manager.start(s.h.request(memory: 1 * gib))
        s.vms.append(late.id)
        let records = s.h.records
        _ = await eventually { records.states(of: late.id).contains(.running) }
        #expect(await s.watch.willSleep(second) == false)
        #expect(s.source.acknowledged == [token, second])
        #expect(s.h.driver(0).pauseCalls == 1)
        #expect(s.h.driver(1).pauseCalls == 1)

        let woke = await s.watch.didWake()
        #expect(woke.changed == s.vms.sorted())
        #expect(s.h.driver(0).resumeCalls == 1)
        #expect(s.h.driver(1).resumeCalls == 1)
        try await s.stopAll()
    }

    @Test func aWakeWithoutASleepChangesNothing() async throws {
        let s = try await Setup(vms: 1)
        #expect(await s.watch.didWake() == VMPauseChange())
        #expect(s.h.driver(0).resumeCalls == 0)
        #expect(s.h.driver(0).pauseCalls == 0)
        #expect(await s.h.manager.pausedVMs.isEmpty)
        #expect(s.reports.reports == [.resumedAfterWake(VMPauseChange())])
        try await s.stopAll()
    }

    @Test func runHandlesTheSourceEventsInOrderAndStopsTheSource() async throws {
        let s = try await Setup(vms: 1)
        let watch = s.watch
        let running = Task { try await watch.run() }
        #expect(await eventually { s.source.started })
        s.source.send(.willSleep(token))
        s.source.send(.didWake)
        #expect(await eventually { s.reports.reports.count == 3 })
        #expect(s.source.acknowledged == [token])
        #expect(s.h.driver(0).pauseCalls == 1)
        #expect(s.h.driver(0).resumeCalls == 1)
        running.cancel()
        try await running.value
        #expect(s.source.stops == 1)
        try await s.stopAll()
    }

    // Review finding 3.3: a notice still queued when `run` is cancelled is answered.
    @Test func aSleepNoticeQueuedAtCancelIsAnswered() async throws {
        let s = try await Setup(vms: 1, behaviours: [.hang])
        let watch = s.watch
        let second = PowerSleepToken(raw: 43)
        let running = Task { try await watch.run() }
        #expect(await eventually { s.source.started })
        s.source.send(.willSleep(token))
        #expect(await eventually { s.h.clock.hasSleeper(until: SleepWatch.acknowledgeLimit) })
        s.source.send(.willSleep(second))
        running.cancel()
        // The first notice ends when the hung pause passes its own limit.
        s.h.clock.advance(by: VMManager.driverCallLimit)
        try await running.value
        #expect(s.source.acknowledged == [token, second])
        #expect(s.source.stops == 1)
        #expect(s.reports.reports.count == 2, "the queued notice is only answered")
        s.factory?.gate.open()
        #expect(await eventually { s.h.driver(0).resumeCalls == 1 })
        try await s.stopAll()
    }

    // Review B-3: a resume that lands after a new sleep was asked keeps the VM paused for it.
    @Test func aLateResumeAfterANewSleepPausesTheVMAgain() async throws {
        let s = try await Setup(vms: 1, behaviours: [.resumeHangs])
        let id = s.vms[0]
        let landings = Counter()
        await s.h.manager.onLateLanding { landings.add() }
        _ = await s.watch.willSleep(token)
        let woke = Outcome<VMPauseChange>()
        Task { woke.set(await s.watch.didWake()) }
        #expect(await drive(s.h.clock) { woke.done })
        #expect(woke.result?.failed.keys.sorted() == [id])

        // The Mac sleeps again while the resume is out. The VM holds the reason already, so
        // the driver is not asked.
        #expect(await s.watch.willSleep(PowerSleepToken(raw: 43)) == false)
        #expect(s.h.driver(0).pauseCalls == 1)

        s.factory?.gate.open()
        #expect(await eventually { s.h.driver(0).pauseCalls == 2 }, "paused again")
        #expect(await s.h.manager.pauseReasons(of: id) == [.sleep])
        #expect(await s.h.manager.pausedVMs == [id])
        #expect(!s.h.log.events.contains(.resumed(id)), "never recorded as running")
        #expect(await eventually { landings.value == 1 }, "review B-6: the landing is told")
        try await s.stopAll()
    }

    // Review B-3, spec is silent: when a wake came after that new sleep, the newest ask wins
    // and the VM runs.
    @Test func aLateResumeAfterANewSleepAndWakeLetsTheVMRun() async throws {
        let s = try await Setup(vms: 1, behaviours: [.resumeHangs])
        let id = s.vms[0]
        _ = await s.watch.willSleep(token)
        let woke = Outcome<VMPauseChange>()
        Task { woke.set(await s.watch.didWake()) }
        #expect(await drive(s.h.clock) { woke.done })
        _ = await s.watch.willSleep(PowerSleepToken(raw: 43))
        let again = Outcome<VMPauseChange>()
        Task { again.set(await s.watch.didWake()) }
        #expect(await drive(s.h.clock) { again.done })
        #expect(again.result?.failed.keys.sorted() == [id], "refused while the first is out")

        s.factory?.gate.open()
        #expect(await eventually { await s.h.manager.pausedVMs.isEmpty })
        #expect(s.h.driver(0).pauseCalls == 1)
        #expect(s.h.log.events.contains(.resumed(id)))
        try await s.stopAll()
    }

    // Review B-4: a resume that passed its limit and then fails is tried again.
    @Test func aLateResumeThatFailsIsTriedAgain() async throws {
        let s = try await Setup(
            vms: 1, behaviours: [.scripted(pause: [], resume: [.hangsThenFails])])
        let id = s.vms[0]
        let landings = Counter()
        await s.h.manager.onLateLanding { landings.add() }
        _ = await s.watch.willSleep(token)
        let woke = Outcome<VMPauseChange>()
        Task { woke.set(await s.watch.didWake()) }
        #expect(await drive(s.h.clock) { woke.done })
        #expect(woke.result?.failed.keys.sorted() == [id])
        #expect(s.factory?.driver(0).resumeAttempts == 1)

        s.factory?.gate.open()
        #expect(
            await drive(s.h.clock) { await s.h.manager.pausedVMs.isEmpty }, "tried again")
        #expect(s.factory?.driver(0).resumeAttempts == 2)
        #expect(s.h.driver(0).resumeCalls == 1)
        #expect(s.h.log.events.contains(.resumed(id)))
        #expect(
            await eventually { landings.value == 2 },
            "review B-6: the landing and the new try are told")
        try await s.stopAll()
    }

    // Review B-4: a resume that fails late after a new sleep is not tried again.
    @Test func aLateResumeThatFailsAfterANewSleepStaysPaused() async throws {
        let s = try await Setup(
            vms: 1, behaviours: [.scripted(pause: [], resume: [.hangsThenFails])])
        let id = s.vms[0]
        _ = await s.watch.willSleep(token)
        let woke = Outcome<VMPauseChange>()
        Task { woke.set(await s.watch.didWake()) }
        #expect(await drive(s.h.clock) { woke.done })
        _ = await s.watch.willSleep(PowerSleepToken(raw: 43))

        s.factory?.gate.open()
        _ = await drive(s.h.clock, until: { false }, steps: 20)
        #expect(s.factory?.driver(0).resumeAttempts == 1)
        #expect(await s.h.manager.pauseReasons(of: id) == [.sleep])
        try await s.stopAll()
    }

    // Review B-5: when the undo of a late pause fails, the VM is recorded as paused for that
    // reason, and the wake resumes it.
    @Test func aLatePauseThatCannotBeUndoneIsRecordedAsPaused() async throws {
        let s = try await Setup(
            vms: 1, behaviours: [.scripted(pause: [.hangs], resume: [.fails])])
        let id = s.vms[0]
        let slept = Outcome<Bool>()
        Task { slept.set(await s.watch.willSleep(token)) }
        #expect(await drive(s.h.clock) { slept.done })
        #expect(await s.h.manager.pauseReasons(of: id).isEmpty)

        s.factory?.gate.open()
        #expect(await eventually { s.factory?.driver(0).resumeAttempts == 1 })
        #expect(await eventually { await s.h.manager.pauseReasons(of: id) == [.sleep] })
        #expect(s.h.log.events.contains(.paused(id, VMManager.lateUndoMessage)))

        let woke = await s.watch.didWake()
        #expect(woke.changed == [id])
        #expect(s.factory?.driver(0).resumeAttempts == 2)
        #expect(await s.h.manager.pausedVMs.isEmpty)
        try await s.stopAll()
    }

    // Review B-5: when the wake came before the late pause, a failed undo is tried again.
    @Test func aFailedUndoAfterAWakeIsTriedAgain() async throws {
        let s = try await Setup(
            vms: 1, behaviours: [.scripted(pause: [.hangs], resume: [.fails])])
        let id = s.vms[0]
        let slept = Outcome<Bool>()
        Task { slept.set(await s.watch.willSleep(token)) }
        #expect(await drive(s.h.clock) { slept.done })
        #expect(await s.watch.didWake() == VMPauseChange())

        s.factory?.gate.open()
        #expect(await eventually { s.factory?.driver(0).resumeAttempts == 1 })
        #expect(
            await drive(s.h.clock) {
                let paused = await s.h.manager.pausedVMs
                return s.factory?.driver(0).resumeAttempts == 2 && paused.isEmpty
            })
        #expect(s.h.log.events.contains(.resumed(id)))
        try await s.stopAll()
    }

    // Review finding 3.8 and 3.4: the live source refuses a second start, and `stop` waits
    // for the watch thread to tear down, so it can start again. It only registers for power
    // notices; nothing sleeps.
    @Test func theSystemSourceRefusesASecondStart() throws {
        let source = SystemPowerSource()
        try source.start { _ in }
        #expect {
            try source.start { _ in }
        } throws: { error in
            (error as? AviaryError)?.code == .invalidState
        }
        source.stop()
        source.stop()
        try source.start { _ in }
        source.stop()
    }
}
