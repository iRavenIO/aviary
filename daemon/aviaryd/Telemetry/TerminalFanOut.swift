import AviaryKit
import Darwin
import Foundation
import Synchronization
import os

// The fan-out between the guest's terminal stream and the host terminals of one run (spec 3.4,
// 14.3; plan ruling T3), with the recording tap (spec 13.9; plan ruling T4).
//
// Each attached terminal is a leg: a `TerminalRelay` over its own socket pair, with its own
// buffer. Every guest frame goes to every leg. A leg's frames go to the guest one at a time, so
// the last resize that arrives wins. The guest keeps no scrollback, so the fan-out keeps the last
// `scrollbackLimit` bytes of output in a ring (E76); a leg that joins gets the ring first and
// then live output, with no gap and no repeat. A leg that falls `lagLimit` bytes behind is cut
// alone with a sentence on its terminal, and the run goes on. The close of the last leg does not
// end the run either (E77): the fan-out stays open, keeps the ring and the recording, and takes
// new legs. It ends on the agent's exit, on `close()` and on `fail(_:)`.
//
// The tap copies guest output (`data` and `stderr`) and the legs' resizes to a `CastRecorder`
// that one task of its own owns. Input from a terminal is never recorded. The tap never blocks
// the guest, and a recording that fails or falls behind stops alone; the run goes on.

/// What a run's standby asks of its terminal (E82). The fan-out asks `beforeFrame` before each
/// frame a terminal sends to the guest, and tells `guestOutput` of each piece of output.
public protocol TerminalStandbyGate: Sendable {
    /// Counts as input, and resumes the VM first when it is on standby. `frame` is the frame
    /// about to be sent, so a line the person submits can begin the agent's turn. Throws when
    /// the resume failed: the frame is then not sent, and its terminal alone is closed.
    func beforeFrame(_ frame: TerminalFrame) async throws(AviaryError)
    /// Output from the guest: the idle time starts again. Returns at once.
    func guestOutput()
    /// Amendment C47: whether the daemon may type into the agent's terminal now. Nil allows it
    /// and counts the typing as the start of work at once; else the plain reason it may not.
    /// It must return at once: the fan-out calls it under its lock.
    func claimTyping() -> String?
    /// Review N7: the daemon's typing that `claimTyping` allowed sent no model request. The
    /// gate closes the turn that claim opened, when nothing else has opened one since.
    func releaseTyping()
}

extension TerminalStandbyGate {
    /// A gate that does not know the agent's turn never lets the daemon type.
    public func claimTyping() -> String? {
        "The run's terminal cannot tell whether the agent's turn has ended."
    }

    /// A gate that never allows typing has nothing to release.
    public func releaseTyping() {}
}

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
    /// E76: how much output a run keeps for a terminal that joins later. 1 MiB.
    public static let scrollbackLimit = 1_048_576

    private struct State {
        var legs: [Int: TerminalRelay] = [:]
        var nextLeg = 0
        var started = false
        var finished = false
        var exit: (code: Int, signal: Int)?
        var exitDelivered = false
        var ring: OutputRing
        /// Takes the queries out of what goes into the ring (M3).
        var sanitizer = ScrollbackSanitizer()
        /// Amendment C47: frames of terminals between their admission and the end of their
        /// send. The daemon types only when none is under way.
        var framesInFlight = 0
        /// The daemon is typing: terminals' frames wait until it has sent its last frame.
        var daemonTyping = false
        /// The frames that wait for the daemon's typing to end.
        var waitingFrames: [CheckedContinuation<Void, Never>] = []
    }

    private enum Gone {
        case closed
        case delivered(code: Int, signal: Int)
        case cut
    }

    private static let logger = Logger(subsystem: "com.iraven.aviary", category: "terminal")

    private let guest: any TerminalGuestLink
    private let handlers: TerminalRelayHandlers
    private let maximumTerminals: Int
    private let legBufferLimit: Int
    private let tap: RecordingTap?
    private let standby: (any TerminalStandbyGate)?
    private let state: Mutex<State>

    /// - Parameters:
    ///   - guest: the guest's terminal channel.
    ///   - handlers: what the coordinator hears. `exitDelivered` comes when the agent's exit
    ///     is known and no terminal is left to take it (the last one got it, or closed, or none
    ///     was attached), and `failed` when the run must fail. `clientClosed` is not called:
    ///     the run does not depend on its terminals (E77).
    ///   - recording: where to record; nil records nothing.
    ///   - recordingStopped: called at most once, with a sentence of ours, when the recording
    ///     cannot open or stops. It runs on the recorder's task, never on the guest's path (ruling
    ///     T11). The run is not touched.
    ///   - standby: the run's standby gate (E82); nil has none.
    public init(
        guest: any TerminalGuestLink, handlers: TerminalRelayHandlers = TerminalRelayHandlers(),
        recording: TerminalRecording? = nil,
        terminalLimit: Int = TerminalFanOut.terminalLimit,
        lagLimit: Int = TerminalFanOut.lagLimit,
        recordingQueueLimit: Int = TerminalFanOut.recordingQueueLimit,
        scrollbackLimit: Int = TerminalFanOut.scrollbackLimit,
        recordingStopped: (@Sendable (String) -> Void)? = nil,
        standby: (any TerminalStandbyGate)? = nil
    ) {
        self.guest = guest
        self.standby = standby
        self.handlers = handlers
        state = Mutex(State(ring: OutputRing(capacity: scrollbackLimit)))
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
        let link = LegLink(
            guest: guest, tap: tap, standby: standby,
            wakeFailed: { [weak self] reason in self?.wakeFailed(id, reason) },
            admit: { [weak self] in await self?.admitFrame() },
            done: { [weak self] in self?.frameDone() })
        let relay = TerminalRelay(
            clientDescriptor: pair[0], guest: link,
            handlers: legHandlers(id), bufferLimit: legBufferLimit)
        enum Admission { case start, wait, ended, full }
        let admission = state.withLock { state -> Admission in
            guard !state.finished, state.exit == nil else { return .ended }
            guard state.legs.count < maximumTerminals else { return .full }
            // Under the lock, so no frame falls between the ring and the leg (E76).
            relay.preload(state.ring.contents)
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
        let legs = state.withLock { state -> [TerminalRelay]? in
            guard !state.finished, state.exit == nil else { return nil }
            switch frame {
            case .data(let bytes), .stderr(let bytes):
                // M3: the replay never holds a query the attaching terminal would answer.
                state.ring.append(state.sanitizer.process(bytes))
            case .exit(let code, let signal): state.exit = (code, signal)
            default: break
            }
            return Array(state.legs.values)
        }
        guard let legs else { return }
        switch frame {
        case .data(let bytes), .stderr(let bytes):
            tap?.output(bytes)
            // E82: output from the guest keeps the run awake.
            standby?.guestOutput()
        default: break
        }
        for leg in legs { leg.receive(frame) }
        // No terminal is attached: nobody will deliver the exit, so it counts as delivered.
        if legs.isEmpty, case .exit(let code, let signal) = frame, finish() {
            handlers.exitDelivered(code, signal)
        }
    }

    // MARK: Legs

    private func legHandlers(_ id: Int) -> TerminalRelayHandlers {
        TerminalRelayHandlers(
            clientClosed: { [weak self] in self?.legGone(id, .closed) },
            // Spec is silent: a terminal whose frame cannot reach the guest fails the run, as the
            // one terminal of M2a does. A frame the relay refuses is `refused`, below.
            failed: { [weak self] reason in self?.fail(reason) },
            exitDelivered: { [weak self] code, signal in
                self?.legGone(id, .delivered(code: code, signal: signal))
            },
            lagged: { [weak self] _ in self?.legGone(id, .cut) },
            // M4: a frame this terminal sent and the relay refuses cuts this terminal alone.
            refused: { [weak self] reason in
                Self.logger.notice("a terminal was closed: \(reason, privacy: .public)")
                self?.legGone(id, .cut)
            })
    }

    /// E82: the VM could not be resumed for a frame of terminal `id`. The frame is not sent,
    /// and this terminal alone is closed before its relay hears of the failure, so the run and
    /// its other terminals go on. The terminal's client sees its connection close.
    private func wakeFailed(_ id: Int, _ reason: String) {
        let relay = state.withLock { $0.legs[id] }
        Self.logger.notice(
            "a terminal was closed: the VM could not be resumed: \(reason, privacy: .public)")
        relay?.close()
        legGone(id, .cut)
    }

    private func legGone(_ id: Int, _ how: Gone) {
        // E77: the last leg going away does not end the run. Only an exit that no leg is left
        // to take is reported, as delivered.
        let exit = state.withLock { state -> (code: Int, signal: Int)? in
            guard !state.finished, state.legs.removeValue(forKey: id) != nil else { return nil }
            if case .delivered = how { state.exitDelivered = true }
            guard state.legs.isEmpty else { return nil }
            return state.exit
        }
        if let exit, finish() { handlers.exitDelivered(exit.code, exit.signal) }
    }

    /// Ends the fan-out once. True for the caller that ended it.
    private func finish() -> Bool {
        let ended = state.withLock {
            state -> ([TerminalRelay], [CheckedContinuation<Void, Never>])? in
            guard !state.finished else { return nil }
            state.finished = true
            defer {
                state.legs = [:]
                state.waitingFrames = []
            }
            return (Array(state.legs.values), state.waitingFrames)
        }
        guard let ended else { return false }
        let (legs, waiting) = ended
        for frame in waiting { frame.resume() }
        for leg in legs { leg.close() }
        tap?.stop()
        return true
    }

    // MARK: The daemon types (amendment C47)

    /// Sends `frames` to the agent's terminal as the daemon's own input, one frame each, in
    /// order, with no terminal's frame between them. Only this fan-out's guest, the agent's
    /// terminal, is written; a shell terminal has no fan-out. Returns nil when every frame was
    /// sent, else the plain reason nothing (or not everything) was sent.
    ///
    /// The check and the start of the send are kept together: under the fan-out's lock it
    /// refuses while a terminal's frame is under way, asks the standby gate (`claimTyping`,
    /// which counts the typing as the start of work in the same step) and then marks the
    /// daemon as typing, so a terminal's frame that comes after waits until the last frame of
    /// the daemon is sent. The frames bypass `beforeFrame`: the daemon's own typing never sets
    /// the input flag, and the gate refused a run on standby, so no wake is needed.
    public func type(_ frames: [[UInt8]]) async -> String? {
        guard !frames.isEmpty, frames.allSatisfy({ !$0.isEmpty }) else {
            return "There is nothing to type."
        }
        let refusal = state.withLock { state -> String? in
            guard !state.finished, state.exit == nil else { return "The run's terminal has ended." }
            guard !state.daemonTyping else { return "The daemon is typing already." }
            guard state.framesInFlight == 0 else {
                return "Somebody is typing into the agent's terminal."
            }
            guard let standby else {
                return "The run's terminal cannot tell whether the agent's turn has ended."
            }
            if let reason = standby.claimTyping() { return reason }
            state.daemonTyping = true
            return nil
        }
        if let refusal { return refusal }
        var failure: String?
        for bytes in frames {
            do {
                try await guest.sendTerminal(.data(bytes))
            } catch {
                failure = "The command could not be sent to the agent's terminal."
                break
            }
        }
        let waiting = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.daemonTyping = false
            defer { state.waitingFrames = [] }
            return state.waitingFrames
        }
        for frame in waiting { frame.resume() }
        // Review N7: a failed send must not leave a turn open that blocks Pause.
        if failure != nil { standby?.releaseTyping() }
        return failure
    }

    /// Review N7 and amendment C66, tier 2: the daemon's typing that `type` sent started no
    /// model request (`/clear`, shift+tab). The standby gate closes the turn it opened and
    /// gives back the apply gate's claim.
    public func releaseTyping() {
        standby?.releaseTyping()
    }

    /// A terminal's frame is about to go to the guest: it waits while the daemon types, then
    /// counts as under way until `frameDone`.
    fileprivate func admitFrame() async {
        while true {
            let admitted = state.withLock { state -> Bool in
                guard state.daemonTyping, !state.finished else {
                    state.framesInFlight += 1
                    return true
                }
                return false
            }
            if admitted { return }
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                let resumeNow = state.withLock { state -> Bool in
                    guard state.daemonTyping, !state.finished else { return true }
                    state.waitingFrames.append(waiter)
                    return false
                }
                if resumeNow { waiter.resume() }
            }
        }
    }

    fileprivate func frameDone() {
        state.withLock { $0.framesInFlight = max($0.framesInFlight - 1, 0) }
    }
}

/// The guest link a leg sends through. A resize is recorded once the guest has it; input is
/// never recorded. With a standby gate, each frame waits for the VM's resume first; frames of a
/// leg go one at a time, so they keep their order while they wait (E82).
private struct LegLink: TerminalGuestLink {
    let guest: any TerminalGuestLink
    let tap: RecordingTap?
    let standby: (any TerminalStandbyGate)?
    let wakeFailed: @Sendable (String) -> Void
    /// Amendment C47: waits while the daemon types, then counts the frame as under way.
    let admit: @Sendable () async -> Void
    /// The frame's send has ended.
    let done: @Sendable () -> Void

    func sendTerminal(_ frame: TerminalFrame) async throws(AviaryError) {
        await admit()
        defer { done() }
        if let standby {
            do {
                try await standby.beforeFrame(frame)
            } catch {
                wakeFailed(error.message)
                throw error
            }
        }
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

/// The last bytes of a run's output, bounded by `capacity` (E76). A ring: appending past the
/// capacity overwrites the oldest bytes.
struct OutputRing: Sendable {
    let capacity: Int
    private var storage: [UInt8] = []
    private var head = 0

    init(capacity: Int) {
        self.capacity = max(capacity, 0)
    }

    var count: Int { storage.count }

    mutating func append(_ bytes: [UInt8]) {
        guard capacity > 0, !bytes.isEmpty else { return }
        if bytes.count >= capacity {
            storage = Array(bytes.suffix(capacity))
            head = 0
            return
        }
        let room = capacity - storage.count
        if room > 0 {
            let fill = min(room, bytes.count)
            storage.append(contentsOf: bytes[0..<fill])
            if fill < bytes.count { overwrite(bytes[fill...]) }
        } else {
            overwrite(bytes[...])
        }
    }

    private mutating func overwrite(_ bytes: ArraySlice<UInt8>) {
        // `storage` is full here, `head` is the oldest byte.
        // Two block copies: to the end of the storage, then from its start.
        var rest = bytes
        while !rest.isEmpty {
            let take = min(rest.count, capacity - head)
            storage.replaceSubrange(head..<(head + take), with: rest.prefix(take))
            rest = rest.dropFirst(take)
            head += take
            if head == capacity { head = 0 }
        }
    }

    /// The bytes held, oldest first.
    var contents: [UInt8] {
        guard storage.count == capacity, head != 0 else { return storage }
        return Array(storage[head...] + storage[..<head])
    }
}
