import AviaryKit
import Darwin
import Foundation
import Synchronization

// The fan-out between the guest's terminal stream and the host terminals of one run (spec 3.4,
// 14.3; plan ruling T3), with the recording tap (spec 13.9; plan ruling T4).
//
// Each attached terminal is a leg: a `TerminalRelay` over its own socket pair, with its own
// buffer. Every guest frame goes to every leg. A leg's frames go to the guest one at a time, so
// the last resize that arrives wins. A leg that joins late gets only what the guest sends from
// then on: the guest keeps no scrollback. A leg that falls `lagLimit` bytes behind is cut alone
// with a sentence on its terminal, and the run goes on. Once the fan-out has started, the close
// of the last leg ends it, which the coordinator treats as a Stop.
//
// The tap copies guest output (`data` and `stderr`) and the legs' resizes to a `CastRecorder`
// that one task of its own owns. Input from a terminal is never recorded. The tap never blocks
// the guest, and a recording that fails or falls behind stops alone; the run goes on.

/// Where a run's terminal is recorded.
public struct TerminalRecording: Sendable {
    /// `runs/<run-id>/`; the recorder creates `terminal.cast` in it.
    public var runFolderPath: String
    public var columns: Int
    public var rows: Int
    public var clock: any TelemetryClock
    public var limit: Int
    /// The write call of the recorder; nil is `Darwin.write`. A test replaces it.
    public var write: (@Sendable (Int32, UnsafeRawPointer, Int) -> Int)?

    public init(
        runFolderPath: String, columns: Int, rows: Int,
        clock: any TelemetryClock = SuspendingTelemetryClock(),
        limit: Int = CastRecorder.maximumBytes,
        write: (@Sendable (Int32, UnsafeRawPointer, Int) -> Int)? = nil
    ) {
        self.write = write
        self.runFolderPath = runFolderPath
        self.columns = columns
        self.rows = rows
        self.clock = clock
        self.limit = limit
    }
}

public final class TerminalFanOut: TerminalReceiver, Sendable {
    /// Spec is silent: how many terminals one run may have. Plan rulings T3 and T9: 4.
    public static let terminalLimit = 4
    /// Spec is silent: how far one terminal may fall behind before it is cut alone. Plan rulings
    /// T3 and T9: 4 MiB, the buffer of the M2a relay.
    public static let lagLimit = TerminalRelay.defaultBufferLimit
    /// Spec is silent: how much output may wait for the recorder. Past it the recording stops
    /// and the run goes on (ruling T4: a recording failure never fails the run). 4 MiB.
    public static let recordingQueueLimit = 4 * 1_048_576

    private struct State {
        var legs: [Int: TerminalRelay] = [:]
        var nextLeg = 0
        var started = false
        var finished = false
        var exit: (code: Int, signal: Int)?
        var exitDelivered = false
    }

    private enum Gone {
        case closed
        case delivered(code: Int, signal: Int)
        case cut
    }

    private let guest: any TerminalGuestLink
    private let handlers: TerminalRelayHandlers
    private let maximumTerminals: Int
    private let legBufferLimit: Int
    private let tap: RecordingTap?
    private let state = Mutex(State())

    /// - Parameters:
    ///   - guest: the guest's terminal channel.
    ///   - handlers: what the coordinator hears. `clientClosed` comes when the last terminal
    ///     closed before the exit was delivered, `exitDelivered` when the last terminal closed
    ///     after one of them got the `exit` frame, and `failed` when the run must fail.
    ///   - recording: where to record; nil records nothing.
    ///   - recordingStopped: called at most once, with a sentence of ours, when the recording
    ///     cannot open or stops. It runs on the recorder's task, never on the guest's path (ruling
    ///     T11). The run is not touched.
    public init(
        guest: any TerminalGuestLink, handlers: TerminalRelayHandlers = TerminalRelayHandlers(),
        recording: TerminalRecording? = nil,
        terminalLimit: Int = TerminalFanOut.terminalLimit,
        lagLimit: Int = TerminalFanOut.lagLimit,
        recordingQueueLimit: Int = TerminalFanOut.recordingQueueLimit,
        recordingStopped: (@Sendable (String) -> Void)? = nil
    ) {
        self.guest = guest
        self.handlers = handlers
        maximumTerminals = max(terminalLimit, 1)
        legBufferLimit = max(lagLimit, 1)
        tap = recording.map {
            RecordingTap($0, queueLimit: recordingQueueLimit, stopped: recordingStopped)
        }
    }

    deinit {
        tap?.stop()
    }

    /// Returns when the recording's file is closed, after `close()` or a failure. The
    /// coordinator waits here before it deletes the run folder (review B, B-10).
    public func recordingClosed() async {
        await tap?.waitUntilClosed()
    }

    /// The terminals attached now.
    public var terminalCount: Int { state.withLock { $0.legs.count } }

    // MARK: Terminals

    /// Attaches one more terminal and returns the client's end of its socket pair. Its relay
    /// owns the other end. Refused with `capacity` when `terminalLimit` terminals are attached,
    /// and with `invalidState` once the run's terminal has ended or the exit has come.
    public func attach() throws(AviaryError) -> FileHandle {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw AviaryError(
                .internal,
                message: "No terminal socket could be made: \(String(cString: strerror(errno)))")
        }
        for descriptor in pair { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }
        let id = state.withLock { state -> Int in
            defer { state.nextLeg += 1 }
            return state.nextLeg
        }
        let relay = TerminalRelay(
            clientDescriptor: pair[0], guest: LegLink(guest: guest, tap: tap),
            handlers: legHandlers(id), bufferLimit: legBufferLimit)
        enum Admission { case start, wait, ended, full }
        let admission = state.withLock { state -> Admission in
            guard !state.finished, state.exit == nil else { return .ended }
            guard state.legs.count < maximumTerminals else { return .full }
            state.legs[id] = relay
            return state.started ? .start : .wait
        }
        switch admission {
        case .start:
            relay.start()
        case .wait:
            break
        case .ended:
            relay.close()
            Darwin.close(pair[1])
            throw AviaryError(.invalidState, message: "The run's terminal has ended.")
        case .full:
            relay.close()
            Darwin.close(pair[1])
            throw AviaryError(
                .capacity,
                message: "The run has \(maximumTerminals) terminals attached already, "
                    + "the most it may have.")
        }
        // The client's handle is the only reference to pair[1], so the relay sees its close.
        return FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
    }

    /// Starts every terminal attached so far; later ones start as they attach. Calling it again
    /// does nothing.
    public func start() {
        let legs = state.withLock { state -> [TerminalRelay] in
            guard !state.started, !state.finished else { return [] }
            state.started = true
            return Array(state.legs.values)
        }
        for leg in legs { leg.start() }
    }

    /// Ends the fan-out and closes every terminal. Nothing is reported.
    public func close() {
        _ = finish()
    }

    /// Fails the run: closes every terminal and reports `reason` through `failed` once.
    public func fail(_ reason: String) {
        if finish() { handlers.failed(reason) }
    }

    // MARK: From the guest

    public func terminalRefused(_ reason: String) {
        fail("The VM's terminal channel was closed: \(reason)")
    }

    /// Takes one frame from the guest and gives it to every terminal. Never blocks.
    public func receive(_ frame: TerminalFrame) {
        let legs = state.withLock { state -> [TerminalRelay] in
            guard !state.finished, state.exit == nil else { return [] }
            if case .exit(let code, let signal) = frame { state.exit = (code, signal) }
            return Array(state.legs.values)
        }
        guard !legs.isEmpty else { return }
        switch frame {
        case .data(let bytes), .stderr(let bytes): tap?.output(bytes)
        default: break
        }
        for leg in legs { leg.receive(frame) }
    }

    // MARK: Legs

    private func legHandlers(_ id: Int) -> TerminalRelayHandlers {
        TerminalRelayHandlers(
            clientClosed: { [weak self] in self?.legGone(id, .closed) },
            // Spec is silent: a terminal that sends a frame the relay refuses, or whose frame
            // cannot reach the guest, fails the run, as the one terminal of M2a does.
            failed: { [weak self] reason in self?.fail(reason) },
            exitDelivered: { [weak self] code, signal in
                self?.legGone(id, .delivered(code: code, signal: signal))
            },
            lagged: { [weak self] _ in self?.legGone(id, .cut) })
    }

    private func legGone(_ id: Int, _ how: Gone) {
        enum Report {
            case none, closed
            case exit(Int, Int)
        }
        let report = state.withLock { state -> Report in
            guard !state.finished, state.legs.removeValue(forKey: id) != nil else { return .none }
            if case .delivered = how { state.exitDelivered = true }
            guard state.legs.isEmpty, state.started else { return .none }
            if state.exitDelivered, let exit = state.exit { return .exit(exit.code, exit.signal) }
            return .closed
        }
        switch report {
        case .none:
            return
        case .closed:
            if finish() { handlers.clientClosed() }
        case .exit(let code, let signal):
            if finish() { handlers.exitDelivered(code, signal) }
        }
    }

    /// Ends the fan-out once. True for the caller that ended it.
    private func finish() -> Bool {
        let legs = state.withLock { state -> [TerminalRelay]? in
            guard !state.finished else { return nil }
            state.finished = true
            defer { state.legs = [:] }
            return Array(state.legs.values)
        }
        guard let legs else { return false }
        for leg in legs { leg.close() }
        tap?.stop()
        return true
    }
}

/// The guest link a leg sends through. A resize is recorded once the guest has it; input is
/// never recorded.
private struct LegLink: TerminalGuestLink {
    let guest: any TerminalGuestLink
    let tap: RecordingTap?

    func sendTerminal(_ frame: TerminalFrame) async throws(AviaryError) {
        try await guest.sendTerminal(frame)
        if case .resize(let rows, let columns) = frame {
            tap?.resize(columns: columns, rows: rows)
        }
    }
}

/// The recording tap: a bounded queue in front of one task that owns the `CastRecorder`.
final class RecordingTap: Sendable {
    enum Event: Sendable {
        case output([UInt8])
        case resize(columns: Int, rows: Int)
    }

    private struct Counts {
        var waiting = 0
        var stopped = false
        var fellBehind = false
    }

    /// Shared with the recorder's task, which gives back what it wrote.
    private final class Shared: Sendable {
        let counts = Mutex(Counts())
    }

    private let continuation: AsyncStream<Event>.Continuation
    private let shared = Shared()
    private let queueLimit: Int
    private let task: Task<Void, Never>

    init(
        _ recording: TerminalRecording, queueLimit: Int,
        stopped: (@Sendable (String) -> Void)? = nil
    ) {
        let (stream, continuation) = AsyncStream.makeStream(
            of: Event.self, bufferingPolicy: .unbounded)
        self.continuation = continuation
        self.queueLimit = max(queueLimit, 1)
        let shared = shared
        // The recorder is made and used in this task only: it is not Sendable.
        task = Task.detached {
            let recorder: CastRecorder
            if let write = recording.write {
                recorder = CastRecorder(
                    runFolderPath: recording.runFolderPath, columns: recording.columns,
                    rows: recording.rows, clock: recording.clock, limit: recording.limit,
                    write: write)
            } else {
                recorder = CastRecorder(
                    runFolderPath: recording.runFolderPath, columns: recording.columns,
                    rows: recording.rows, clock: recording.clock, limit: recording.limit)
            }
            var reported = false
            // Ruling T11: the reason goes out once, from this task and never from the guest's path.
            func report(_ reason: String?) {
                guard !reported, let reason else { return }
                reported = true
                stopped?(reason)
            }
            report(recorder.stopReason)
            for await event in stream {
                switch event {
                case .output(let bytes):
                    recorder.output(bytes)
                    shared.counts.withLock { $0.waiting -= bytes.count }
                case .resize(let columns, let rows):
                    recorder.resize(cols: columns, rows: rows)
                }
                report(recorder.stopReason)
            }
            recorder.close()
            report(recorder.stopReason)
            if shared.counts.withLock({ $0.fellBehind }) {
                report("The terminal recording stopped: the recorder fell behind the terminal.")
            }
        }
    }

    func output(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        enum Take { case queue, stop, drop }
        let take = shared.counts.withLock { state -> Take in
            guard !state.stopped else { return .drop }
            guard state.waiting + bytes.count <= queueLimit else {
                // Spec is silent: a recorder that falls this far behind stops recording, and
                // what was written so far stays.
                state.stopped = true
                state.fellBehind = true
                return .stop
            }
            state.waiting += bytes.count
            return .queue
        }
        switch take {
        case .queue: continuation.yield(.output(bytes))
        case .stop: continuation.finish()
        case .drop: break
        }
    }

    func resize(columns: Int, rows: Int) {
        let open = shared.counts.withLock { !$0.stopped }
        if open { continuation.yield(.resize(columns: columns, rows: rows)) }
    }

    /// Ends the recording once what waits is written.
    func stop() {
        shared.counts.withLock { $0.stopped = true }
        continuation.finish()
    }

    /// Returns when the recorder has closed the file. For tests.
    func waitUntilClosed() async {
        await task.value
    }
}
