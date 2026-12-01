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

    public init(
        clientClosed: @escaping @Sendable () -> Void = {},
        failed: @escaping @Sendable (String) -> Void = { _ in },
        exitDelivered: @escaping @Sendable (Int, Int) -> Void = { _, _ in }
    ) {
        self.clientClosed = clientClosed
        self.failed = failed
        self.exitDelivered = exitDelivered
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

    private struct State {
        var queue: [[UInt8]] = []
        var buffered = 0
        var finished = false
        var exit: (code: Int, signal: Int)?
        var started = false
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
        enum Outcome { case queued, tooSlow, ignored }
        let outcome = state.withLock { state -> Outcome in
            guard !state.finished, state.exit == nil else { return .ignored }
            guard state.buffered + bytes.count <= bufferLimit else { return .tooSlow }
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
        case .ignored: break
        }
    }

    /// Writes queued frames to the client. After the `exit` frame is written, closes the socket.
    private func writeClient() async {
        for await _ in wake {
            while true {
                let (batch, exit) = state.withLock { state -> ([UInt8], (Int, Int)?) in
                    guard !state.finished else { return ([], nil) }
                    let bytes = state.queue.flatMap { $0 }
                    state.queue = []
                    // Frames after `exit` are never queued, so an exit in this state is last.
                    return (bytes, state.exit.map { ($0.code, $0.signal) })
                }
                if batch.isEmpty { break }
                do {
                    try await client.write(batch)
                } catch {
                    if finish() { handlers.clientClosed() }
                    return
                }
                state.withLock { $0.buffered -= batch.count }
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
                    fail("The client sent a terminal frame the relay refuses: \(error.message)")
                    return
                }
                guard let frame else { break }
                do {
                    try await guest.sendTerminal(frame)
                } catch {
                    fail("The frame could not be passed to the guest: \(error.message)")
                    return
                }
            }
        }
    }

    /// Ends the relay once. True for the caller that ended it.
    private func finish() -> Bool {
        let first = state.withLock { state -> Bool in
            defer { state.finished = true }
            return !state.finished
        }
        guard first else { return false }
        wakeContinuation.finish()
        client.close()
        for task in tasks.withLock({ $0 }) { task.cancel() }
        return true
    }
}
