import AviaryKit
import Darwin
import Synchronization

// The relay between a client's socket and the guest's terminal channel (spec 14.3, plan ruling
// R5). `startRun` hands the client one end of a socket pair; the relay owns the other end.
//
// Both legs carry the same frames (`TerminalFrame`). From the client the relay accepts the frames
// that travel to the guest and forwards them in order. From the guest it takes frames through
// `receive`, which never blocks: they wait in a buffer of at most `bufferLimit` bytes until the
// writer has passed them to the client. A client that is too slow to keep within the buffer
// fails the run with the reason, and the guest is never held back by it.
//
// The reads and writes of the client's socket are the blocking calls of `FileDescriptorConnection`
// on their own queues. No timer and no polling.

/// What the relay reports. Each callback is called at most once, from the relay's own tasks.
public struct TerminalRelayHandlers: Sendable {
    /// The client closed its socket, or the read failed, before the agent's exit was delivered.
    public var clientClosed: @Sendable () -> Void
    /// The relay failed, with the reason: the client was too slow, or sent a frame it may not.
    public var failed: @Sendable (String) -> Void
    /// The `exit` frame reached the client and the relay closed the socket.
    public var exitDelivered: @Sendable (_ code: Int, _ signal: Int) -> Void
    /// Set by the fan-out (plan ruling T3): a client that falls `bufferLimit` bytes behind is
    /// cut alone instead of failing the run. The relay drops what waits for it, writes one
    /// sentence on its terminal, closes it and reports the reason here; nothing else is reported
    /// for it afterwards. When nil, a slow client goes to `failed` (one terminal, M2a).
    public var lagged: (@Sendable (String) -> Void)?
    /// Set by the fan-out (M4): a frame from this client that the relay refuses closes this
    /// terminal alone, with the reason here, instead of failing the run. When nil, it goes to
    /// `failed`. A frame that cannot reach the guest still goes to `failed`.
    public var refused: (@Sendable (String) -> Void)?

    public init(
        clientClosed: @escaping @Sendable () -> Void = {},
        failed: @escaping @Sendable (String) -> Void = { _ in },
        exitDelivered: @escaping @Sendable (Int, Int) -> Void = { _, _ in },
        lagged: (@Sendable (String) -> Void)? = nil,
        refused: (@Sendable (String) -> Void)? = nil
    ) {
        self.clientClosed = clientClosed
        self.failed = failed
        self.exitDelivered = exitDelivered
        self.lagged = lagged
        self.refused = refused
    }
}

/// The sending side of the guest's terminal channel, as the relay needs it. `GuestChannels`
/// conforms.
public protocol TerminalGuestLink: Sendable {
    func sendTerminal(_ frame: TerminalFrame) async throws(AviaryError)
}

extension GuestChannels: TerminalGuestLink {}

public final class TerminalRelay: TerminalReceiver, Sendable {
    /// Spec is silent: how much of the guest's output may wait for a slow client. 4 MiB.
    public static let defaultBufferLimit = 4 * 1_048_576

    /// Spec is silent: how long a client that was cut for lag has to take the sentence that
    /// says so before its socket is closed anyway. One second.
    public static let cutGrace = Duration.seconds(1)

    /// The sentence a client that was cut for lag finds on its terminal (plan ruling T3).
    public static func cutSentence(bufferLimit: Int) -> String {
        "\r\n[Aviary: this terminal was closed because more than \(bufferLimit) bytes of the "
            + "agent's output waited for it. The run goes on.]\r\n"
    }

    private struct State {
        var queue: [[UInt8]] = []
        var buffered = 0
        var finished = false
        var exit: (code: Int, signal: Int)?
        var started = false
        /// Cut for lag: only the sentence is written, input is no longer forwarded, and nothing
        /// is reported after `lagged`.
        var cut = false
    }

    private let client: FileDescriptorConnection
    private let guest: any TerminalGuestLink
    private let handlers: TerminalRelayHandlers
    private let bufferLimit: Int
    private let state = Mutex(State())
    private let wake: AsyncStream<Void>
    private let wakeContinuation: AsyncStream<Void>.Continuation
    private let tasks = Mutex<[Task<Void, Never>]>([])

    /// A relay over the client's socket. The relay takes over `clientDescriptor` and closes it.
    public init(
        clientDescriptor: Int32, guest: any TerminalGuestLink,
        handlers: TerminalRelayHandlers = TerminalRelayHandlers(),
        bufferLimit: Int = TerminalRelay.defaultBufferLimit
    ) {
        client = FileDescriptorConnection(adopting: clientDescriptor)
        self.guest = guest
        self.handlers = handlers
        self.bufferLimit = max(bufferLimit, 1)
        (wake, wakeContinuation) = AsyncStream.makeStream(
            of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    /// Starts relaying. Calling it again does nothing.
    public func start() {
        let first = state.withLock { state -> Bool in
            defer { state.started = true }
            return !state.started && !state.finished
        }
        guard first else { return }
        let reader = Task { await self.readClient() }
        let writer = Task { await self.writeClient() }
        tasks.withLock { $0 = [reader, writer] }
    }

    /// Ends the relay and closes the client's socket. Nothing is reported.
    public func close() {
        _ = finish()
    }

    /// Fails the relay from outside, for example when the guest's channel was refused. Closes
    /// the client's socket and reports `reason` through `failed`.
    public func fail(_ reason: String) {
        if finish() { handlers.failed(reason) }
    }

    // MARK: From the guest

    /// The guest's terminal channel was refused: no exit frame will come, so the client is not
    /// left waiting.
    public func terminalRefused(_ reason: String) {
        fail("The VM's terminal channel was closed: \(reason)")
    }

    /// Takes one frame from the guest. Never blocks.
    public func receive(_ frame: TerminalFrame) {
        let bytes: [UInt8]
        do {
            bytes = try frame.frame(direction: .fromGuest).encoded()
        } catch {
            fail("The guest sent a terminal frame the relay refuses: \(error.message)")
            return
        }
        enum Outcome { case queued, tooSlow, cut, ignored }
        let cutsAlone = handlers.lagged != nil
        let sentence = cutsAlone ? cutFrame() : []
        let isExit: Bool
        if case .exit = frame { isExit = true } else { isExit = false }
        let outcome = state.withLock { state -> Outcome in
            guard !state.finished, state.exit == nil, !state.cut else { return .ignored }
            // The exit frame is the last one and small, so it is queued past the limit: it never
            // cuts or fails a slow client, which would then never learn the exit code (review B,
            // B-9). The limit holds for every other frame.
            guard isExit || state.buffered + bytes.count <= bufferLimit else {
                guard cutsAlone else { return .tooSlow }
                // What waits is dropped; only the batch in the writer is still counted.
                let dropped = state.queue.reduce(0) { $0 + $1.count }
                state.queue = [sentence]
                state.buffered += sentence.count - dropped
                state.cut = true
                return .cut
            }
            state.queue.append(bytes)
            state.buffered += bytes.count
            if case .exit(let code, let signal) = frame { state.exit = (code, signal) }
            return .queued
        }
        switch outcome {
        case .queued: wakeContinuation.yield()
        case .tooSlow:
            fail(
                "The client's terminal is too slow: more than \(bufferLimit) bytes of the "
                    + "agent's output wait for it.")
        case .cut:
            wakeContinuation.yield()
            // The writer closes the socket once the sentence is written; a client that does not
            // read at all is closed after the grace.
            let grace = Task { [weak self] in
                guard (try? await Task.sleep(for: Self.cutGrace)) != nil else { return }
                self?.close()
            }
            tasks.withLock { $0.append(grace) }
            handlers.lagged?(
                "A terminal was too slow and was closed: more than \(bufferLimit) bytes of the "
                    + "agent's output waited for it.")
        case .ignored: break
        }
    }

    /// Queues earlier output (the fan-out's scrollback, E76) ahead of everything else, as `data`
    /// frames. Call it before the relay gets any frame. At most half of the buffer limit is
    /// taken, the newest bytes, so the replay alone never cuts the client. Never reports.
    func preload(_ output: [UInt8]) {
        let room = max(bufferLimit / 2, 0)
        let bytes = output.suffix(room)
        guard !bytes.isEmpty else { return }
        var encoded: [[UInt8]] = []
        var size = 0
        var index = bytes.startIndex
        while index < bytes.endIndex {
            let end = min(index + Self.replayChunk, bytes.endIndex)
            guard
                let frame = try? TerminalFrame.data(Array(bytes[index..<end]))
                    .frame(direction: .fromGuest).encoded()
            else { return }
            encoded.append(frame)
            size += frame.count
            index = end
        }
        let queued = state.withLock { state -> Bool in
            guard !state.finished, state.exit == nil, !state.cut else { return false }
            // The replay stays within the limit with its frame headers.
            guard state.buffered + size <= bufferLimit else { return false }
            state.queue.insert(contentsOf: encoded, at: 0)
            state.buffered += size
            return true
        }
        if queued { wakeContinuation.yield() }
    }

    /// The size of one replay frame, well under the frame payload limit.
    static let replayChunk = 16 * 1024

    private func cutFrame() -> [UInt8] {
        let text = Array(Self.cutSentence(bufferLimit: bufferLimit).utf8)
        return (try? TerminalFrame.data(text).frame(direction: .fromGuest).encoded()) ?? []
    }

    /// Writes queued frames to the client. After the `exit` frame is written, closes the socket.
    private func writeClient() async {
        for await _ in wake {
            while true {
                let (batch, exit, cut) = state.withLock {
                    state -> ([UInt8], (Int, Int)?, Bool) in
                    guard !state.finished else { return ([], nil, false) }
                    let bytes = state.queue.flatMap { $0 }
                    state.queue = []
                    // Frames after `exit` are never queued, so an exit in this state is last.
                    // After a cut nothing is queued after the sentence.
                    return (bytes, state.exit.map { ($0.code, $0.signal) }, state.cut)
                }
                if batch.isEmpty { break }
                do {
                    try await client.write(batch)
                } catch {
                    if finish() { handlers.clientClosed() }
                    return
                }
                state.withLock { $0.buffered -= batch.count }
                if cut {
                    close()
                    return
                }
                if let exit {
                    if finish() { handlers.exitDelivered(exit.0, exit.1) }
                    return
                }
            }
        }
    }

    // MARK: From the client

    /// Reads frames from the client and forwards them to the guest, one at a time and in order.
    private func readClient() async {
        var decoder = TerminalFrame.makeDecoder()
        while true {
            let chunk: [UInt8]
            do {
                chunk = try await client.read(maxLength: 64 * 1024)
            } catch {
                if finish() { handlers.clientClosed() }
                return
            }
            if chunk.isEmpty {
                // The client closed. Not a fault when the relay has ended already.
                if finish() { handlers.clientClosed() }
                return
            }
            var input = chunk[...]
            while true {
                let frame: TerminalFrame?
                do {
                    guard let raw = try decoder.next(from: &input) else { break }
                    frame = try TerminalFrame.decode(frame: raw, direction: .toGuest)
                } catch {
                    let reason =
                        "The client sent a frame the relay refuses: " + error.message
                    guard let refused = handlers.refused else {
                        fail(reason)
                        return
                    }
                    // M4: this terminal alone is closed; the run and its other terminals go on.
                    if finish() { refused(reason) }
                    return
                }
                guard let frame else { break }
                // A client that was cut for lag, or a leg that has finished, sends nothing more
                // to the guest from the rest of its read (review B, B-8).
                if state.withLock({ $0.cut || $0.finished }) {
                    close()
                    return
                }
                do {
                    try await guest.sendTerminal(frame)
                } catch {
                    fail("The frame could not be passed to the guest: \(error.message)")
                    return
                }
            }
        }
    }

    /// Ends the relay once. True for the caller that ended it, unless the client was cut for
    /// lag: that was reported already, so nothing more is.
    private func finish() -> Bool {
        let (first, cut) = state.withLock { state -> (Bool, Bool) in
            defer { state.finished = true }
            return (!state.finished, state.cut)
        }
        guard first else { return false }
        wakeContinuation.finish()
        client.close()
        for task in tasks.withLock({ $0 }) { task.cancel() }
        return !cut
    }
}
