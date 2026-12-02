import AviaryKit
import AviaryTelemetry
import Foundation
import IOKit
import IOKit.pwr_mgt
import Synchronization

// MARK: Power source

/// The system's word that one sleep may go ahead. Sleep waits for it, or for the system's own
/// time limit.
public struct PowerSleepToken: Sendable, Hashable {
    public let raw: Int

    public init(raw: Int) {
        self.raw = raw
    }
}

/// What the power source tells its watch.
public enum PowerEvent: Sendable, Equatable {
    /// The Mac is about to sleep. The sleep waits until `acknowledgeSleep` is called with the
    /// token.
    case willSleep(PowerSleepToken)
    /// The Mac is awake again.
    case didWake
}

/// Where sleep and wake come from: `SystemPowerSource` in the daemon, a fake in tests.
public protocol PowerSource: AnyObject, Sendable {
    /// Starts sending events to `handler`, from any thread, in the order they happen.
    func start(_ handler: @escaping @Sendable (PowerEvent) -> Void) throws(AviaryError)
    /// Lets the sleep of `token` go ahead.
    func acknowledgeSleep(_ token: PowerSleepToken)
    /// Stops sending events. Safe to call more than once.
    func stop()
}

// MARK: Sleep watch

/// Pauses every VM before the Mac sleeps and resumes them on wake (ADR 0007, "Sleep and wake";
/// plan ruling T5).
///
/// Before sleep, every running VM gains the pause reason `sleep`, and the sleep is allowed once
/// the pauses are done, or after `acknowledgeLimit` at the latest, whatever the pauses did. A
/// pause that fails is reported by the manager and that VM runs on. On wake the reason `sleep`
/// is taken away: the VMs with no other reason resume and their heartbeat age starts again; a
/// VM also paused for disk space stays paused.
public actor SleepWatch {
    /// Plan ruling T5 and T9: the sleep is allowed after 20 seconds at the latest. The system
    /// itself waits about 30 seconds. A starting value, not a configuration key.
    public static let acknowledgeLimit: Duration = .seconds(20)

    /// Spec is silent on the wording. The message of the `paused` event of a VM paused for
    /// sleep.
    public static let pauseMessage = "Paused because the Mac is going to sleep."

    /// What the watch did, for the host events of ADR 0007.
    public enum Report: Sendable, Equatable {
        /// The pauses for sleep finished.
        case pausedForSleep(VMPauseChange)
        /// The sleep was allowed. `atLimit` is true when the pauses had not finished in time.
        case sleepAllowed(atLimit: Bool)
        /// The Mac woke and the reason `sleep` was taken away.
        case resumedAfterWake(VMPauseChange)
    }

    private let manager: VMManager
    private let source: any PowerSource
    private let clock: any TelemetryClock
    private let limit: Duration
    private let report: @Sendable (Report) -> Void
    private let pending = PendingSleeps()

    /// - Parameters:
    ///   - clock: for the limit; the suspending clock in the daemon, a manual one in tests.
    ///   - report: told of every pause, allowed sleep and wake. Return quickly.
    public init(
        manager: VMManager,
        source: any PowerSource,
        clock: any TelemetryClock = SuspendingTelemetryClock(),
        limit: Duration = SleepWatch.acknowledgeLimit,
        report: @escaping @Sendable (Report) -> Void = { _ in }
    ) {
        self.manager = manager
        self.source = source
        self.clock = clock
        self.limit = limit
        self.report = report
    }

    /// Starts the source and handles its events, one at a time and in order, until the task
    /// is cancelled. Then every sleep notice not yet answered is answered, and the source is
    /// stopped (plan ruling T10). Throws when the source cannot start.
    public func run() async throws(AviaryError) {
        let (stream, continuation) = AsyncStream.makeStream(
            of: PowerEvent.self, bufferingPolicy: .unbounded)
        let pending = self.pending
        try source.start { event in
            if case .willSleep(let token) = event { pending.arrived(token) }
            continuation.yield(event)
        }
        await withTaskCancellationHandler {
            for await event in stream {
                // Once cancelled, a notice still queued is only answered, below.
                if Task.isCancelled { break }
                if case .willSleep = event { pending.taken() }
                await handle(event)
            }
        } onCancel: {
            continuation.finish()
        }
        for token in pending.takeAll() {
            source.acknowledgeSleep(token)
        }
        source.stop()
    }

    /// Handles one event. `run` calls it; tests call it directly.
    public func handle(_ event: PowerEvent) async {
        switch event {
        case .willSleep(let token):
            _ = await willSleep(token)
        case .didWake:
            _ = await didWake()
        }
    }

    /// Pauses every VM for sleep, then allows the sleep: when the pauses are done, or at the
    /// limit. Returns true when the limit was reached first. A pause still under way at the
    /// limit goes on; the manager makes a later wake wait for it.
    ///
    /// A second sleep without a wake between pauses only the VMs started since; it is allowed
    /// the same way.
    public func willSleep(_ token: PowerSleepToken) async -> Bool {
        let manager = self.manager
        let report = self.report
        let pause = Task {
            let change = await manager.pauseAll(reason: .sleep, message: Self.pauseMessage)
            report(.pausedForSleep(change))
        }
        let clock = self.clock
        let limit = self.limit
        // Accepted and left (plan ruling T10, review finding 3.5): the limit is a task on the
        // shared pool, with no backstop timer outside Swift concurrency.
        let timer = Task { try? await clock.sleep(for: limit) }
        let atLimit = await withCheckedContinuation {
            (continuation: CheckedContinuation<Bool, Never>) in
            let once = ResumeOnce(continuation)
            Task {
                await pause.value
                once.resume(false)
            }
            Task {
                await timer.value
                once.resume(true)
            }
        }
        timer.cancel()
        pending.answered(token)
        source.acknowledgeSleep(token)
        report(.sleepAllowed(atLimit: atLimit))
        return atLimit
    }

    /// Takes the reason `sleep` away from every VM. The VMs with no other reason resume and
    /// their heartbeat age starts again. A wake without a sleep before it changes nothing. A
    /// resume that fails is tried again (`VMManager.resumeRetries`, plan ruling T10); the
    /// tries end early when a new sleep notice waits, so that notice is answered in time.
    public func didWake() async -> VMPauseChange {
        let pending = self.pending
        let change = await manager.resumeAllRetrying(
            reason: .sleep, goOn: { !pending.hasWaiting })
        report(.resumedAfterWake(change))
        return change
    }
}

/// The sleep notices `run` received and has not answered, and how many of them still wait in
/// the queue.
private final class PendingSleeps: Sendable {
    private let state = Mutex<(open: Set<PowerSleepToken>, waiting: Int)>(([], 0))

    var hasWaiting: Bool { state.withLock { $0.waiting > 0 } }

    func arrived(_ token: PowerSleepToken) {
        state.withLock {
            $0.open.insert(token)
            $0.waiting += 1
        }
    }

    func taken() {
        state.withLock { $0.waiting = max(0, $0.waiting - 1) }
    }

    func answered(_ token: PowerSleepToken) {
        _ = state.withLock { $0.open.remove(token) }
    }

    func takeAll() -> [PowerSleepToken] {
        state.withLock { state in
            defer { state = ([], 0) }
            return state.open.sorted { $0.raw < $1.raw }
        }
    }
}

/// Resumes a continuation the first time only.
private final class ResumeOnce: Sendable {
    private let continuation: Mutex<CheckedContinuation<Bool, Never>?>

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = Mutex(continuation)
    }

    func resume(_ value: Bool) {
        let pending = continuation.withLock { stored -> CheckedContinuation<Bool, Never>? in
            defer { stored = nil }
            return stored
        }
        pending?.resume(returning: value)
    }
}

// MARK: The system's power source

/// The live power source: `IORegisterForSystemPower` on its own thread and run loop (the daemon
/// has no AppKit run loop). Idle sleep queries are allowed at once.
///
/// Plan ruling T10: the source keeps every sleep notice it handed on and has not answered.
/// `stop()` answers them all, and a notice that arrives with no handler is answered at once,
/// so no sleep waits for the system's own limit because the watch ended. The IOKit objects are
/// made and torn down on the watch thread only, after its run loop returned; `stop()` only
/// stops the run loop and waits for the thread. A second `start` while one runs is refused.
///
/// Not exercised by any test: a real sleep needs an attended Mac and no test may put it to
/// sleep. It is kept this small on purpose; the owner checks it by hand (owner test plan).
public final class SystemPowerSource: PowerSource, @unchecked Sendable {
    // The IOKit message numbers are C macros Swift does not import (IOMessage.h).
    private static let canSystemSleep: UInt32 = 0xE000_0270
    private static let systemWillSleep: UInt32 = 0xE000_0280
    private static let systemHasPoweredOn: UInt32 = 0xE000_0300

    /// Spec is silent: how long one run of the watch thread's run loop lasts before it checks
    /// again whether it should stop. `stop()` wakes it at once; this only bounds a missed wake.
    private static let runLoopSlice: CFTimeInterval = 60

    private struct State {
        /// From `start` until the watch thread has torn everything down.
        var running = false
        var stopping = false
        var rootPort: io_connect_t = 0
        var runLoop: CFRunLoop?
        var handler: (@Sendable (PowerEvent) -> Void)?
        /// The sleep notices handed to `handler` and not answered yet.
        var open: Set<Int> = []
        var thread: Thread?
        var done: DispatchSemaphore?
    }

    // The run loop is not Sendable, so a plain lock guards the state. Every
    // `IOAllowPowerChange` runs under it, so none can use a port the thread has closed.
    private let lock = NSLock()
    private var state = State()

    private func withState<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&state)
    }

    public init() {}

    public func start(_ handler: @escaping @Sendable (PowerEvent) -> Void) throws(AviaryError) {
        let started = Mutex<Bool?>(nil)
        let ready = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            defer { done.signal() }
            var port: IONotificationPortRef?
            var notifier: io_object_t = 0
            let root = IORegisterForSystemPower(
                Unmanaged.passUnretained(self).toOpaque(), &port, Self.callback, &notifier)
            guard root != 0, let port else {
                withState { $0 = State() }
                started.withLock { $0 = false }
                ready.signal()
                return
            }
            CFRunLoopAddSource(
                CFRunLoopGetCurrent(),
                IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .defaultMode)
            withState {
                $0.rootPort = root
                $0.runLoop = CFRunLoopGetCurrent()
                $0.handler = handler
            }
            started.withLock { $0 = true }
            ready.signal()
            while !withState({ $0.stopping }) {
                _ = CFRunLoopRunInMode(.defaultMode, Self.runLoopSlice, false)
            }
            // Torn down here, on the thread whose run loop delivered the callbacks.
            withState { state in
                for token in state.open { IOAllowPowerChange(root, token) }
                state = State()
            }
            IODeregisterForSystemPower(&notifier)
            IOServiceClose(root)
            IONotificationPortDestroy(port)
        }
        thread.name = "aviaryd.sleepwatch"
        let reserved = withState { state -> Bool in
            guard !state.running else { return false }
            state = State()
            state.running = true
            state.thread = thread
            state.done = done
            return true
        }
        guard reserved else {
            throw AviaryError(.invalidState, message: "The sleep watch is already running.")
        }
        thread.start()
        ready.wait()
        guard started.withLock({ $0 }) == true else {
            throw AviaryError(.internal, message: "Could not watch for sleep and wake.")
        }
    }

    public func acknowledgeSleep(_ token: PowerSleepToken) {
        withState { state in
            if state.open.remove(token.raw) != nil, state.rootPort != 0 {
                IOAllowPowerChange(state.rootPort, token.raw)
            }
        }
    }

    public func stop() {
        let stopping = withState { state -> (CFRunLoop?, Thread?, DispatchSemaphore?)? in
            guard state.running, !state.stopping else { return nil }
            state.stopping = true
            state.handler = nil
            return (state.runLoop, state.thread, state.done)
        }
        guard let (runLoop, thread, done) = stopping else { return }
        if let runLoop {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) {
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
            CFRunLoopWakeUp(runLoop)
        }
        if Thread.current !== thread { done?.wait() }
    }

    private func deliver(_ message: UInt32, _ argument: UnsafeMutableRawPointer?) {
        let token = Int(bitPattern: argument)
        let event: PowerEvent?
        switch message {
        case Self.canSystemSleep:
            withState { state in
                if state.rootPort != 0 { IOAllowPowerChange(state.rootPort, token) }
            }
            event = nil
        case Self.systemWillSleep:
            event = .willSleep(PowerSleepToken(raw: token))
        case Self.systemHasPoweredOn:
            event = .didWake
        default:
            event = nil
        }
        guard let event else { return }
        let handler = withState { state -> (@Sendable (PowerEvent) -> Void)? in
            guard let handler = state.handler else {
                // No one to hand the notice to: the sleep is allowed at once.
                if case .willSleep = event, state.rootPort != 0 {
                    IOAllowPowerChange(state.rootPort, token)
                }
                return nil
            }
            if case .willSleep = event { state.open.insert(token) }
            return handler
        }
        handler?(event)
    }

    private static let callback: IOServiceInterestCallback = { refcon, _, message, argument in
        guard let refcon else { return }
        Unmanaged<SystemPowerSource>.fromOpaque(refcon).takeUnretainedValue()
            .deliver(message, argument)
    }
}
