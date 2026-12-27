import AviaryKit
import Darwin
import Dispatch
import Synchronization
import Virtualization
import os

// The host side of the guest channels (a vsock server, turned round).
//
// `aviary-guest` listens on vsock ports below 1024 and `aviaryd` connects in: control 1020,
// terminal 1021, events 1022, bulk 1023. The host holds one connection per
// channel at a time and opens a new one only after the old one has closed, so the guest's resend
// after a reconnect still works.
//
// No timeout here ends a VM. Without a `hello` after 60 seconds, or with the
// heartbeat silent for too long, the VM is reported as "no response from the VM" and nothing is
// stopped, for run and build VMs alike. The person or the step
// timeout of a build decides what happens next.

// MARK: Connections

/// One open byte stream to a guest port.
public protocol GuestConnection: Sendable {
    /// Reads up to `maxLength` bytes. Returns an empty array at the end of the stream and after
    /// `close()`. Nothing is read before it is asked for, so a slow reader slows the guest down
    /// and the host holds no more than one read's bytes.
    func read(maxLength: Int) async throws(AviaryError) -> [UInt8]
    /// Writes every byte, in one piece with respect to other writes on this connection.
    func write(_ bytes: [UInt8]) async throws(AviaryError)
    /// Closes the connection. A read or write in progress ends. Safe to call more than once.
    func close()
}

/// A connection that can end its writing side alone (half-close), for the port forward relay.
public protocol HalfClosableConnection: GuestConnection {
    /// Ends the writing side after every write before it; reading goes on.
    func closeWrite() async
}

/// Opens connections to the guest's ports. The real form wraps the virtio socket device of one
/// VM; tests pass socket pairs.
public protocol GuestConnector: Sendable {
    /// Connects to `port`. Throws while the guest does not listen there yet.
    func connect(to port: GuestPort) async throws(AviaryError) -> any GuestConnection
}

/// A `GuestConnection` over a stream socket's file descriptor.
///
/// Reads and writes block, each on its own serial queue, so they never block a Swift
/// concurrency thread and a read and a write can wait at the same time. The guest writes in
/// blocking mode, and so does the host. `close()` shuts the socket down, which ends
/// a blocked read or write, and hands the descriptor to its closer once both queues are idle, so
/// the number can never be reused under a running call.
public final class FileDescriptorConnection: HalfClosableConnection {
    private let descriptor: Int32
    private let closer: @Sendable () -> Void
    private let readQueue = DispatchQueue(label: "aviary.guest-channel.read")
    private let writeQueue = DispatchQueue(label: "aviary.guest-channel.write")
    private let closed = Mutex(false)

    /// A connection over `descriptor`. `closer` releases the descriptor once, after `close()`;
    /// for a virtio socket connection it closes the framework's connection object.
    public init(descriptor: Int32, closer: @escaping @Sendable () -> Void) {
        self.descriptor = descriptor
        self.closer = closer
        // A write to a socket whose peer has gone must fail with EPIPE, not kill aviaryd with
        // SIGPIPE. The call fails harmlessly on a descriptor that is not a socket.
        var on: Int32 = 1
        _ = setsockopt(
            descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// A connection that owns `descriptor` and closes it with `close(2)`.
    public convenience init(adopting descriptor: Int32) {
        self.init(descriptor: descriptor, closer: { _ = Darwin.close(descriptor) })
    }

    deinit {
        // Every queued call holds a reference, so none is running now.
        if !closed.withLock({ $0 }) { closer() }
    }

    public func read(maxLength: Int) async throws(AviaryError) -> [UInt8] {
        let result = await withCheckedContinuation {
            (continuation: CheckedContinuation<Result<[UInt8], AviaryError>, Never>) in
            readQueue.async { continuation.resume(returning: self.blockingRead(maxLength)) }
        }
        return try result.get()
    }

    public func write(_ bytes: [UInt8]) async throws(AviaryError) {
        let result = await withCheckedContinuation {
            (continuation: CheckedContinuation<Result<Void, AviaryError>, Never>) in
            writeQueue.async { continuation.resume(returning: self.blockingWrite(bytes)) }
        }
        try result.get()
    }

    public func close() {
        let first = closed.withLock { (isClosed: inout Bool) -> Bool in
            defer { isClosed = true }
            return !isClosed
        }
        guard first else { return }
        _ = shutdown(descriptor, SHUT_RDWR)
        let idle = DispatchGroup()
        readQueue.async(group: idle) {}
        writeQueue.async(group: idle) {}
        idle.notify(queue: .global(), execute: closer)
    }

    /// Ends the writing side only, after every write queued before it (TCP half-close). The
    /// peer reads the end of the stream; reads here go on.
    public func closeWrite() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writeQueue.async {
                if !self.isClosed { _ = shutdown(self.descriptor, SHUT_WR) }
                continuation.resume()
            }
        }
    }

    private var isClosed: Bool { closed.withLock { $0 } }

    private func blockingRead(_ maxLength: Int) -> Result<[UInt8], AviaryError> {
        guard !isClosed, maxLength > 0 else { return .success([]) }
        var buffer = [UInt8](repeating: 0, count: maxLength)
        while true {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, maxLength)
            }
            if count >= 0 { return .success(Array(buffer.prefix(count))) }
            let code = errno
            if code == EINTR { continue }
            if isClosed { return .success([]) }
            return .failure(Self.failure("Reading from", code))
        }
    }

    private func blockingWrite(_ bytes: [UInt8]) -> Result<Void, AviaryError> {
        var offset = 0
        while offset < bytes.count {
            if isClosed { return .failure(Self.failure("Writing to", EPIPE)) }
            let count = bytes.withUnsafeBytes {
                Darwin.write(descriptor, $0.baseAddress! + offset, bytes.count - offset)
            }
            if count >= 0 {
                offset += count
                continue
            }
            let code = errno
            if code == EINTR { continue }
            return .failure(Self.failure("Writing to", code))
        }
        return .success(())
    }

    private static func failure(_ action: String, _ code: Int32) -> AviaryError {
        AviaryError(
            .internal,
            message: "\(action) a guest channel failed: \(String(cString: strerror(code))).")
    }
}

/// The real connector: the virtio socket device of one VM.
///
/// The framework wants every call on the VM's queue, so the device is touched only there. The
/// framework's connection object is kept until the channel closes, and closed on that queue.
public final class VirtioSocketConnector: GuestConnector, @unchecked Sendable {
    // @unchecked: `device` is used only on `queue`, which the framework requires anyway.
    private let device: VZVirtioSocketDevice
    private let queue: DispatchQueue

    /// A connector for `device`, the virtio socket device of a VM that runs on `queue`.
    public init(device: VZVirtioSocketDevice, queue: DispatchQueue) {
        self.device = device
        self.queue = queue
    }

    public func connect(to port: GuestPort) async throws(AviaryError) -> any GuestConnection {
        let queue = self.queue
        let result = await ConnectRace.run(
            limit: Self.connectLimit, queue: queue,
            start: { answer in
                queue.async {
                    self.device.connect(toPort: port.rawValue) { outcome in
                        switch outcome {
                        case .success(let connection):
                            let box = VirtioConnectionBox(connection)
                            let channel = FileDescriptorConnection(
                                descriptor: connection.fileDescriptor,
                                closer: { queue.async { box.connection.close() } })
                            answer(.success(channel))
                        case .failure(let error):
                            answer(
                                .failure(
                                    AviaryError(
                                        .invalidState,
                                        message: "The guest does not listen on vsock port "
                                            + "\(port.rawValue) yet: "
                                            + error.localizedDescription)))
                        }
                    }
                }
            },
            late: { $0.close() },
            timedOut: {
                AviaryError(
                    .invalidState,
                    message: "The connection to vsock port \(port.rawValue) did not answer in "
                        + "30 seconds.")
            })
        return try result.get()
    }

    /// The longest wait for the framework's answer to a connect.
    static let connectLimit: Duration = .seconds(30)
}

/// Races a connect that answers through a callback against a time limit. The first of the two resumes the caller; a connection that comes after the limit
/// is handed to `late`, which closes it, and a late failure is dropped.
enum ConnectRace {
    typealias Answer = @Sendable (Result<any GuestConnection, AviaryError>) -> Void

    static func run(
        limit: Duration, queue: DispatchQueue,
        start: @escaping @Sendable (_ answer: @escaping Answer) -> Void,
        late: @escaping @Sendable (any GuestConnection) -> Void,
        timedOut: @escaping @Sendable () -> AviaryError
    ) async -> Result<any GuestConnection, AviaryError> {
        await withCheckedContinuation {
            (continuation: CheckedContinuation<Result<any GuestConnection, AviaryError>, Never>)
            in
            let once = Mutex(false)
            let take: @Sendable () -> Bool = {
                once.withLock { done in
                    defer { done = true }
                    return !done
                }
            }
            let parts = limit.components
            let nanoseconds =
                Int(clamping: parts.seconds) &* 1_000_000_000
                &+ Int(parts.attoseconds / 1_000_000_000)
            queue.asyncAfter(deadline: .now() + .nanoseconds(max(0, nanoseconds))) {
                if take() { continuation.resume(returning: .failure(timedOut())) }
            }
            start { outcome in
                if take() {
                    continuation.resume(returning: outcome)
                } else if case .success(let connection) = outcome {
                    late(connection)
                }
            }
        }
    }
}

/// Keeps the framework's connection object alive while the channel is open.
private final class VirtioConnectionBox: @unchecked Sendable {
    // @unchecked: the connection is closed on the VM's queue only.
    let connection: VZVirtioSocketConnection

    init(_ connection: VZVirtioSocketConnection) {
        self.connection = connection
    }
}

// MARK: Settings, records and status

/// The timings and limits of the guest channels of one VM.
public struct GuestChannelSettings: Sendable, Equatable {
    /// How long to wait for `hello` before the VM is reported as "no response
    /// from the VM". The run is not failed for it; only the report is made.
    public var helloWait: Duration
    /// How long the heartbeat may be silent before the same report (`HeartbeatMonitor`).
    public var heartbeatSilence: Duration
    /// How often the host checks for both. Once a second.
    public var monitorInterval: Duration
    /// The pause between two attempts to connect while the guest does not
    /// listen yet, and before a reconnect. 100 ms, small against the 10 seconds to `hello`.
    /// The host retries until the guest listens or the channels close.
    public var connectRetry: Duration
    /// Acknowledge every 64 events.
    public var ackEvery: Int
    /// Or every 100 ms.
    public var ackInterval: Duration
    /// The per-VM rate limit.
    public var rateLimit: RateLimit
    /// The protocol number this host speaks. The host accepts it and the one before.
    public var protocolCurrent: Int
    /// Control messages from the guest that the host may hold before its
    /// reader takes them. A guest that sends more is refused and its control channel closed.
    public var inboundLimit: Int
    /// How long a terminal frame for the guest waits for the terminal channel
    /// to open. The guest refuses that port until `configureRun`, so the host's first
    /// connection is closed and the next one comes `connectRetry` later; a client that types
    /// or pipes at once sends its first frame inside that gap.
    public var terminalOpenWait: Duration
    /// How long the host waits for the guest's answer to the open frame of a
    /// forwarded connection. 15 seconds: above the guest's 10 seconds for the
    /// frame plus its 5 second dial. No answer in time closes the connection.
    public var forwardAnswerWait: Duration

    public init(
        helloWait: Duration = .seconds(60),
        heartbeatSilence: Duration = HeartbeatMonitor.defaultSilence,
        monitorInterval: Duration = .seconds(1),
        connectRetry: Duration = .milliseconds(100),
        ackEvery: Int = EventIngest.defaultAckEvery,
        ackInterval: Duration = EventIngest.defaultAckInterval,
        rateLimit: RateLimit = .perVM,
        protocolCurrent: Int = GuestProtocol.current,
        inboundLimit: Int = 256,
        terminalOpenWait: Duration = .seconds(10),
        forwardAnswerWait: Duration = .seconds(15)
    ) {
        self.helloWait = helloWait
        self.heartbeatSilence = heartbeatSilence
        self.monitorInterval = monitorInterval
        self.connectRetry = connectRetry
        self.ackEvery = ackEvery
        self.ackInterval = ackInterval
        self.rateLimit = rateLimit
        self.protocolCurrent = protocolCurrent
        self.inboundLimit = max(inboundLimit, 1)
        self.terminalOpenWait = terminalOpenWait
        self.forwardAnswerWait = forwardAnswerWait
    }
}

/// Why a VM is reported as "no response from the VM".
public enum NoResponseReason: String, Sendable, Equatable, Hashable {
    /// No `hello` within `helloWait` of the start.
    case noHello
    /// No heartbeat within `heartbeatSilence`.
    case heartbeatSilent
}

/// Whether the guest answers.
public enum GuestResponse: Sendable, Equatable, Hashable {
    /// Started, no `hello` yet, and the wait is not over.
    case waitingForHello
    /// The guest said hello and its heartbeat is recent.
    case responding
    /// "No response from the VM". The VM keeps running.
    case noResponse(NoResponseReason)
}

/// Something that happened on the guest channels, for the VM's records and log.
public enum GuestChannelRecord: Sendable, Equatable, Hashable {
    case connected(GuestPort)
    case disconnected(GuestPort)
    /// A `hello` the host accepted.
    case hello(GuestHello)
    /// A guest whose protocol number the host does not accept. The message says to rebuild the
    /// image. Spec is silent on the channels: every one is closed and none is opened again
    /// on this boot, since the guest waits for a rebuild.
    case incompatibleGuest(String)
    /// A frame or message the host refused. The string is the refusal's message.
    /// Spec is silent on what follows: the channel is closed and not opened again on this boot,
    /// since a guest agent that broke the protocol once cannot be trusted on that channel. A
    /// close by the guest, in contrast, is followed by a reconnect, also when the stream ends
    /// inside a frame (`GuestChannelNotice.streamCutShort`).
    case refused(GuestPort, String)
    case noResponse(NoResponseReason)
    /// The guest answers again after a `noResponse`.
    case responding
    /// The VM went over its rate limit; the host slows its reading of this channel.
    case rateLimited(GuestPort)
    /// Events that never arrived (no gap event is recorded yet).
    case eventGap(ClosedRange<Int>)
}

/// Something worth a line in the VM's log that is not a fault of the guest: the channels go on.
///
/// These are apart from `GuestChannelRecord` so that code that switches over every record
/// needs no change for them.
public enum GuestChannelNotice: Sendable, Equatable, Hashable {
    /// The guest agent restarted within one boot: a hello with a new `guestInstanceId`. The
    /// events channel starts again from sequence number 1.
    case guestRestarted(previous: GuestHello, current: GuestHello)
    /// A connection ended inside a frame, for example because the guest agent was killed while
    /// it wrote. The host connects again, as after a clean close. The
    /// string says how far the frame got.
    case streamCutShort(GuestPort, String)
    /// Answers of the guest that never arrived: the guest kept more than it could while no
    /// control connection was open.
    case answersLost(ClosedRange<Int>)
}

extension GuestChannelNotice {
    /// The notice as one line for the VM's console log or a build log.
    public var message: String {
        switch self {
        case .guestRestarted(let previous, let current):
            return "The guest agent restarted within this boot: instance "
                + "\(previous.guestInstanceId) ended and \(current.guestInstanceId) said hello. "
                + "Its events start again from sequence 1."
        case .streamCutShort(let port, let detail):
            return "The connection on vsock port \(port.rawValue) ended inside a frame "
                + "(\(detail)). The host connects again."
        case .answersLost(let lost):
            let which =
                lost.count == 1
                ? "Answer \(lost.lowerBound)" : "Answers \(lost.lowerBound) to \(lost.upperBound)"
            return "\(which) of the guest never arrived: the guest could not keep them while no "
                + "control connection was open."
        }
    }
}

/// Where the guest channels send what they learn. Every handler is called on the channels'
/// actor and must return quickly.
public struct GuestChannelHandlers: Sendable {
    public var record: @Sendable (GuestChannelRecord) -> Void
    /// Build step output, in the order the guest sent it, each piece once. For the build log.
    public var stepOutput: @Sendable (StepOutput) -> Void
    /// The gap hook: the sequence numbers of events that were lost.
    public var eventGap: @Sendable (ClosedRange<Int>) -> Void
    /// Notices for the VM's log.
    public var notice: @Sendable (GuestChannelNotice) -> Void

    public init(
        record: @escaping @Sendable (GuestChannelRecord) -> Void = { _ in },
        stepOutput: @escaping @Sendable (StepOutput) -> Void = { _ in },
        eventGap: @escaping @Sendable (ClosedRange<Int>) -> Void = { _ in },
        notice: @escaping @Sendable (GuestChannelNotice) -> Void = { _ in }
    ) {
        self.record = record
        self.stepOutput = stepOutput
        self.eventGap = eventGap
        self.notice = notice
    }
}

/// A snapshot of the guest channels of one VM.
public struct GuestChannelsStatus: Sendable, Equatable {
    public var response: GuestResponse
    /// The last `hello` the host accepted, on any connection of this boot.
    public var hello: GuestHello?
    /// True while the control channel is open and its guest has said hello: `send` works.
    public var ready: Bool
    public var connected: Set<GuestPort>
    /// Channels closed by a refusal, with the refusal's message.
    public var refused: [GuestPort: String]
    /// The rebuild message for a guest with an older protocol.
    public var incompatibleGuest: String?
    /// The highest event sequence number received. A step's `stepResult` names the last event
    /// the guest sent for it (`StepResult.lastEventSequence`); the step's output is complete
    /// once this number has reached it. Events lost in a gap count as received here, since they
    /// will never come (`GuestChannelRecord.eventGap`).
    public var lastEventSequence: Int
    /// How many events connections the host has opened on this boot. It grows by one with each
    /// reconnect, so a caller of `reconnectEvents()` can see that the new connection came.
    public var eventsConnections: Int

    public init(
        response: GuestResponse, hello: GuestHello?, ready: Bool, connected: Set<GuestPort>,
        refused: [GuestPort: String], incompatibleGuest: String?, lastEventSequence: Int,
        eventsConnections: Int = 0
    ) {
        self.response = response
        self.hello = hello
        self.ready = ready
        self.connected = connected
        self.refused = refused
        self.incompatibleGuest = incompatibleGuest
        self.lastEventSequence = lastEventSequence
        self.eventsConnections = eventsConnections
    }
}

// MARK: Guest channels

/// The kind of VM the channels belong to. A run VM also opens the terminal channel (port 1021);
/// a build VM never does. An image session VM is a build VM that also opens root shells (port
/// 1019); everything else of it is a build VM.
public enum GuestVMKind: Sendable, Equatable, Hashable {
    case build
    case run
    case session
}

/// Takes the frames the guest sends on the terminal channel, in order. Called on the channels'
/// actor; it must return quickly and never block.
public protocol TerminalReceiver: Sendable {
    func receive(_ frame: TerminalFrame)
    /// The host refused what the guest sent on the terminal channel. The channel is not opened
    /// again, so no further frame and no `exit` frame will come.
    func terminalRefused(_ reason: String)
}

extension TerminalReceiver {
    public func terminalRefused(_ reason: String) {}
}

/// The guest channels of one VM: connecting, the `hello` check, the heartbeat, the events and
/// their acknowledgements, and the rate limit.
///
/// Spec is silent on which channels the host opens. A build VM gets the control and events
/// channels. A run VM also gets the terminal channel. The bulk channel
/// carries the saved agent state of a run VM and nothing else: the host opens
/// one connection to it for each restore or save it asks for, and closes it after. No bulk
/// connection exists at any other time, so the guest has nowhere to send a frame the host did
/// not ask for. The guest still holds its port, so no unprivileged guest process can take it
///
/// The owner calls `close()` when the VM stops. Until then the running channels keep the object
/// alive.
public actor GuestChannels {
    /// The words.
    public static let noResponseMessage = "No response from the VM."
    /// The ports the host opens on a build VM.
    public static let openedPorts: [GuestPort] = [.control, .events]
    /// The ports the host opens on a run VM: the build VM's and the terminal.
    public static let runPorts: [GuestPort] = [.control, .terminal, .events]
    /// The most bytes one read takes from a channel.
    static let readChunk = 64 * 1024

    /// Control messages from the guest other than `hello` and `heartbeat`: `ready`, `status`,
    /// `stepResult` and `manifest`, in order. One reader only. It ends when the channels close.
    public nonisolated let inbound: AsyncStream<GuestControlMessage>

    private let inboundContinuation: AsyncStream<GuestControlMessage>.Continuation
    private var siftReportRoom = SiftReportRoom()
    private let connector: any GuestConnector
    private let settings: GuestChannelSettings
    private let clock: any TelemetryClock
    private let handlers: GuestChannelHandlers
    private let kind: GuestVMKind
    private var terminalReceiver: (any TerminalReceiver)?

    private var limiter: RateLimiter
    private var ingest: EventIngest
    private var heartbeat = HeartbeatMonitor()
    private var throttledPorts: Set<GuestPort> = []
    private var connections: [GuestPort: any GuestConnection] = [:]
    private var tasks: [Task<Void, Never>] = []
    private var ackTask: Task<Void, Never>?
    private var startedAt: Duration?
    private var lastHello: GuestHello?
    private var helloOnControl = false
    private var response = GuestResponse.waitingForHello
    private var incompatibleMessage: String?
    private var refusals: [GuestPort: String] = [:]
    private var closed = false
    private var helloWaiters: [Int: CheckedContinuation<Result<GuestHello, AviaryError>, Never>] =
        [:]
    private var nextWaiter = 0
    /// Counts the guest's instances (`guestInstanceId`). An events connection made under an
    /// earlier instance takes no more events once a new instance said hello.
    private var instanceGeneration = 0
    /// The number of the last answer passed on, in the guest's numbering of its current
    /// instance (`GuestHello.nextAnswer`).
    private var answersReceived = 0
    /// The number the next answer on the open control connection has.
    private var nextAnswerNumber = 1
    /// Events connections opened so far (`GuestChannelsStatus.eventsConnections`).
    private var eventsConnections = 0
    /// The open transfer on the bulk channel, or nil. At most one at a time.
    private var bulk: BulkTransfer?
    /// Numbers the transfers, so a call that waited does not act on a later transfer.
    private var bulkGeneration = 0
    /// The shell connections on port 1019, at most `ShellLimits.perRun`.
    private let shells = GuestShellConnections()
    private let sshConnections = GuestShellConnections()
    /// The connections to the browser channel on port 1016.
    private let browserConnections = GuestShellConnections()

    public init(
        connector: any GuestConnector,
        settings: GuestChannelSettings = GuestChannelSettings(),
        clock: any TelemetryClock = SuspendingTelemetryClock(),
        handlers: GuestChannelHandlers = GuestChannelHandlers(),
        kind: GuestVMKind = .build
    ) {
        self.kind = kind
        self.connector = connector
        self.settings = settings
        self.clock = clock
        self.handlers = handlers
        limiter = RateLimiter(limit: settings.rateLimit)
        ingest = EventIngest(ackEvery: settings.ackEvery, ackInterval: settings.ackInterval)
        (inbound, inboundContinuation) = AsyncStream.makeStream(
            of: GuestControlMessage.self, bufferingPolicy: .bufferingOldest(settings.inboundLimit))
    }

    /// Starts connecting. The wait for `hello` starts now. Calling it again does nothing.
    public func start() {
        guard startedAt == nil, !closed else { return }
        startedAt = clock.now()
        for port in kind == .run ? Self.runPorts : Self.openedPorts {
            tasks.append(Task { await self.runChannel(port) })
        }
        tasks.append(Task { await self.monitor() })
    }

    /// Closes every channel and stops connecting. The VM itself is not touched.
    public func close() {
        guard !closed else { return }
        closed = true
        endBulk()
        shells.closeAll()
        sshConnections.closeAll()
        browserConnections.closeAll()
        for connection in connections.values { connection.close() }
        for task in tasks { task.cancel() }
        ackTask?.cancel()
        inboundContinuation.finish()
        failHelloWaiters(AviaryError(.invalidState, message: "The guest channels are closed."))
    }

    /// The current state.
    public func status() -> GuestChannelsStatus {
        GuestChannelsStatus(
            response: response, hello: lastHello,
            ready: helloOnControl && connections[.control] != nil,
            connected: Set(connections.keys), refused: refusals,
            incompatibleGuest: incompatibleMessage, lastEventSequence: ingest.lastSequence,
            eventsConnections: eventsConnections)
    }

    /// Closes the open events connection, so the host connects again and the guest sends again
    /// every event the host has not acknowledged. For a caller that waits for events
    /// a `stepResult` named and that do not come on the connection there is. Does nothing while no events connection is open.
    public func reconnectEvents() {
        connections[.events]?.close()
    }

    /// Sets who takes the guest's terminal frames. A run VM only. Call it before the agent starts:
    /// a terminal frame that comes while no receiver is set is refused and closes the channel.
    public func attachTerminal(_ receiver: any TerminalReceiver) {
        terminalReceiver = receiver
    }

    /// Sends one terminal frame to the guest, in order with the frames sent before it. Throws
    /// unless this is a run VM with the terminal channel open, and for a frame that may not
    /// travel to the guest.
    public func sendTerminal(_ frame: TerminalFrame) async throws(AviaryError) {
        let bytes = try frame.frame(direction: .toGuest).encoded()
        guard kind == .run else {
            throw AviaryError(.invalidState, message: "A build VM has no terminal channel.")
        }
        // The actor is free during each pause, so the channel can open meanwhile. The relay
        // sends one frame at a time, so the frames keep their order.
        let pause = Duration.milliseconds(20)
        var waited = Duration.zero
        while connections[.terminal] == nil {
            if let error = unavailable() { throw error }
            guard waited < settings.terminalOpenWait else {
                throw AviaryError(
                    .invalidState, message: "The VM's terminal channel is not open.")
            }
            do { try await Task.sleep(for: pause) } catch {
                throw AviaryError(.invalidState, message: "The terminal frame was not sent.")
            }
            waited += pause
        }
        guard let connection = connections[.terminal] else {
            throw AviaryError(.invalidState, message: "The VM's terminal channel is not open.")
        }
        try await connection.write(bytes)
    }

    /// The time since the last heartbeat, on the clock that stands still during sleep.
    public func heartbeatAge() -> Duration? {
        heartbeat.age(now: clock.now())
    }

    /// Starts the heartbeat age again, for the wake from sleep.
    public func resetHeartbeat() {
        heartbeat.reset(now: clock.now())
    }

    /// Waits until the guest has said hello on the open control channel, with no time limit
    /// Throws when the channels close, the guest's protocol is refused or the control
    /// channel was closed by a refusal, and when the task is cancelled.
    public func waitForHello() async throws(AviaryError) -> GuestHello {
        if helloOnControl, connections[.control] != nil, let lastHello { return lastHello }
        if let error = unavailable() { throw error }
        let id = nextWaiter
        nextWaiter += 1
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation {
                (continuation: CheckedContinuation<Result<GuestHello, AviaryError>, Never>) in
                helloWaiters[id] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        return try result.get()
    }

    /// Sends one control message to the guest. Throws unless the control channel is open and
    /// its guest has said hello.
    ///
    /// A message that breaks a limit of `GuestLimits`, for example a script that is too long,
    /// fails at once, before any connection is used, with an error that names the field and the
    /// limit. Nothing is sent then.
    public func send(_ message: HostControlMessage) async throws(AviaryError) {
        let bytes: [UInt8]
        do {
            bytes = try message.frame().encoded()
        } catch {
            throw AviaryError(
                error.code,
                message: "The \(message.typeName) message breaks a limit of the guest protocol, "
                    + "so it was not sent: \(error.message)")
        }
        guard helloOnControl, let connection = connections[.control] else {
            throw unavailable()
                ?? AviaryError(.invalidState, message: "The VM's guest agent is not connected.")
        }
        try await connection.write(bytes)
    }

    // MARK: Shell terminals

    /// The shell connections open now, those being opened included.
    public var shellCount: Int { shells.count }

    /// Opens one shell: a new connection on port 1019 with the resize as its first frame. The
    /// caller owns the connection and relays it (`ShellRelay`); its `close()` frees the slot.
    /// `close()` of the channels closes every shell. Nothing of a shell is recorded. A run VM
    /// whose guest said hello with protocol 3 or later only.
    public func openShell(rows: Int, columns: Int) async throws(AviaryError) -> any GuestConnection
    {
        guard kind == .run || kind == .session else {
            throw AviaryError(.invalidState, message: "A build VM has no shell terminals.")
        }
        guard ShellLimits.dimension.contains(rows), ShellLimits.dimension.contains(columns) else {
            throw AviaryError(.invalidState, message: ShellLimits.sizeMessage)
        }
        let first = try TerminalFrame.resize(rows: rows, columns: columns)
            .frame(direction: .toGuest).encoded()
        if let error = unavailable() { throw error }
        guard helloOnControl, connections[.control] != nil, let hello = lastHello else {
            throw AviaryError(.invalidState, message: "The VM's guest agent is not connected.")
        }
        // A guest of protocol 2 does not listen on port 1019: the host never connects there
        // for such a guest.
        guard hello.protocolNumber >= GuestProtocol.firstShellProtocol else {
            throw AviaryError(.invalidState, message: GuestProtocol.noShellsMessage)
        }
        let slot = try shells.take()
        let connection: any GuestConnection
        do {
            connection = try await connector.connect(to: .shell)
        } catch {
            shells.slots.giveBack(slot)
            throw AviaryError(
                .invalidState, message: "The shell terminal could not be opened: \(error.message)")
        }
        guard !closed, let tracked = shells.admit(slot, connection) else {
            connection.close()
            shells.slots.giveBack(slot)
            throw AviaryError(.invalidState, message: "The guest channels are closed.")
        }
        do {
            try await tracked.write(first)
        } catch {
            tracked.close()
            throw AviaryError(
                .invalidState, message: "The shell terminal could not be opened: \(error.message)")
        }
        return tracked
    }

    /// Opens one connection to the SSH gate: a new connection on port 1017. There is no frame
    /// protocol: the bytes on it are SSH, and the caller owns the connection and relays it. Its
    /// `close()` frees the slot, and `close()` of the channels closes every one. A run VM whose
    /// guest said hello with protocol 12 or later only.
    public func openSSH() async throws(AviaryError) -> any GuestConnection {
        guard kind == .run else {
            throw AviaryError(.invalidState, message: "Only a run VM has an SSH gate.")
        }
        if let error = unavailable() { throw error }
        guard helloOnControl, connections[.control] != nil, let hello = lastHello else {
            throw AviaryError(.invalidState, message: "The VM's guest agent is not connected.")
        }
        // A guest before protocol 12 does not listen on port 1017.
        guard hello.protocolNumber >= GuestProtocol.firstSSHProtocol else {
            throw AviaryError(.invalidState, message: GuestProtocol.noSSHMessage)
        }
        let slot = try sshConnections.take()
        let connection: any GuestConnection
        do {
            connection = try await connector.connect(to: .ssh)
        } catch {
            sshConnections.slots.giveBack(slot)
            throw AviaryError(
                .invalidState, message: "The SSH gate could not be opened: \(error.message)")
        }
        guard !closed, let tracked = sshConnections.admit(slot, connection) else {
            connection.close()
            sshConnections.slots.giveBack(slot)
            throw AviaryError(.invalidState, message: "The guest channels are closed.")
        }
        return tracked
    }

    /// Opens one connection to the browser channel on port 1016. The
    /// caller owns it and reads it with a `BrowserStreamDecoder`: everything on it is the
    /// guest's and untrusted. Its `close()` frees the slot, and `close()` of the channels closes
    /// every one. A run VM whose guest said hello with protocol 13 or later only; an
    /// older guest gets `GuestProtocol.noBrowserMessage`.
    public func openBrowser() async throws(AviaryError) -> any GuestConnection {
        guard kind == .run else {
            throw AviaryError(.invalidState, message: "Only a run VM has a browser.")
        }
        if let error = unavailable() { throw error }
        guard helloOnControl, connections[.control] != nil, let hello = lastHello else {
            throw AviaryError(.invalidState, message: "The VM's guest agent is not connected.")
        }
        // A guest before protocol 13 does not listen on port 1016.
        guard hello.protocolNumber >= GuestProtocol.firstBrowserProtocol else {
            throw AviaryError(.invalidState, message: GuestProtocol.noBrowserMessage)
        }
        let slot = try browserConnections.take()
        let connection: any GuestConnection
        do {
            connection = try await connector.connect(to: .browser)
        } catch {
            browserConnections.slots.giveBack(slot)
            throw AviaryError(
                .invalidState,
                message: "The browser channel could not be opened: \(error.message)")
        }
        guard !closed, let tracked = browserConnections.admit(slot, connection) else {
            connection.close()
            browserConnections.slots.giveBack(slot)
            throw AviaryError(.invalidState, message: "The guest channels are closed.")
        }
        return tracked
    }

    /// Opens one forwarded connection: a new connection on port 1018, the open frame for
    /// `guestPort`, and the guest's answer. On ready the caller owns the connection and relays
    /// raw bytes on it; a refusal or a bad answer closes it and throws. A run VM whose guest
    /// said hello with protocol 5 or later only. Nothing of the connection is recorded.
    public func openPortForward(guestPort: Int) async throws(AviaryError) -> any GuestConnection {
        guard kind == .run else {
            throw AviaryError(.invalidState, message: "A build VM forwards no ports.")
        }
        let first = try PortForwardFrame.open(port: guestPort)
        if let error = unavailable() { throw error }
        guard helloOnControl, connections[.control] != nil, let hello = lastHello else {
            throw AviaryError(.invalidState, message: "The VM's guest agent is not connected.")
        }
        // A guest before protocol 5 does not listen on port 1018: the host never connects there.
        guard hello.protocolNumber >= GuestProtocol.firstPortForwardProtocol else {
            throw AviaryError(.invalidState, message: GuestProtocol.noPortForwardMessage)
        }
        let connection = try await connector.connect(to: .forward)
        // The answer is bounded: no answer in `forwardAnswerWait` closes the connection, and so
        // does a cancel of the caller (`PortRelay.close()` while the open is under way).
        let expired = ForwardDeadline()
        let clock = self.clock
        let wait = settings.forwardAnswerWait
        let deadline = Task {
            do { try await clock.sleep(for: wait) } catch { return }
            expired.fire()
            connection.close()
        }
        defer { deadline.cancel() }
        let answer = await withTaskCancellationHandler {
            () async -> Result<Void, AviaryError> in
            if Task.isCancelled {
                return .failure(
                    AviaryError(.invalidState, message: "The forwarded connection was closed."))
            }
            do throws(AviaryError) {
                try await connection.write(first)
                let header = try await Self.readExactly(connection, PortForwardFrame.headerLength)
                let length = try PortForwardFrame.answerPayloadLength(header: header)
                let payload = try await Self.readExactly(connection, length)
                let answer = try PortForwardFrame.decodeAnswer(header + payload)
                if case .refused(let reason) = answer {
                    return .failure(
                        AviaryError(
                            .invalidState,
                            message: "The guest refused the forwarded connection: "
                                + "\(PortForwardFrame.words(reason))."))
                }
                return .success(())
            } catch {
                return .failure(error)
            }
        } onCancel: {
            connection.close()
        }
        switch answer {
        case .success where !expired.fired && !Task.isCancelled:
            return connection
        case .success:
            connection.close()
            throw Self.unanswered(expired)
        case .failure(let error):
            connection.close()
            if expired.fired { throw Self.unanswered(expired) }
            throw error
        }
    }

    private static func unanswered(_ expired: ForwardDeadline) -> AviaryError {
        guard expired.fired else {
            return AviaryError(.invalidState, message: "The forwarded connection was closed.")
        }
        return AviaryError(
            .invalidState, message: "The guest did not answer the forwarded connection in time.")
    }

    /// Set once the time for a forwarded connection's answer is over.
    private final class ForwardDeadline: Sendable {
        private let state = Mutex(false)
        var fired: Bool { state.withLock { $0 } }
        func fire() { state.withLock { $0 = true } }
    }

    /// Reads exactly `count` bytes, never more: raw bytes follow the answer.
    private static func readExactly(_ connection: any GuestConnection, _ count: Int)
        async throws(AviaryError) -> [UInt8]
    {
        var bytes: [UInt8] = []
        while bytes.count < count {
            let chunk = try await connection.read(maxLength: count - bytes.count)
            guard !chunk.isEmpty else {
                throw AviaryError(
                    .invalidState, message: "The guest closed the forwarded connection.")
            }
            bytes += chunk
        }
        return bytes
    }

    // MARK: Bulk transfers

    /// Opens the bulk channel for one transfer the host asks for: `.toGuest` for a restore,
    /// `.fromGuest` for a save. `persist` is the run's list from `configureRun`; a save takes
    /// records below its entries only. Throws for a build VM, while another transfer is open,
    /// after the guest broke the bulk protocol once on this boot, and when `closeBulk()` or
    /// `close()` ends the wait for the guest. A run VM only.
    public func openBulk(
        _ direction: GuestBulkDirection, persist: [String]
    ) async throws(AviaryError) {
        guard kind == .run else {
            throw AviaryError(.invalidState, message: "A build VM has no saved agent state.")
        }
        if let error = unavailable() { throw error }
        if let refusal = refusals[.bulk] { throw AviaryError(.invalidState, message: refusal) }
        guard bulk == nil else {
            throw AviaryError(
                .invalidState, message: "A transfer on the bulk channel is open already.")
        }
        bulkGeneration += 1
        let transfer = BulkTransfer(
            generation: bulkGeneration, direction: direction, persist: persist)
        bulk = transfer
        var opened: (any GuestConnection)?
        while opened == nil {
            do {
                opened = try await connector.connect(to: .bulk)
            } catch {
                let goOn = bulk === transfer && !Task.isCancelled
                guard goOn, await pause() else {
                    if bulk === transfer { bulk = nil }
                    throw AviaryError(
                        .invalidState,
                        message: "The bulk channel could not be opened: \(error.message)")
                }
            }
        }
        guard let connection = opened, bulk === transfer, !closed else {
            opened?.close()
            if bulk === transfer { bulk = nil }
            throw AviaryError(
                .invalidState, message: "The transfer ended before the bulk channel opened.")
        }
        transfer.connection = connection
        handlers.record(.connected(.bulk))
        if direction == .toGuest {
            // Nothing may come from the guest on a transfer to it. The watcher refuses the
            // first byte.
            let generation = transfer.generation
            transfer.watcher = Task { await self.watchToGuest(generation, connection) }
        }
    }

    /// Sends a `restoreState` or a `collectState` on the control channel. Throws unless the
    /// bulk channel is open for it: a request goes out only for a transfer the host opened.
    public func sendStateRequest(_ request: AgentStateRequest) async throws(AviaryError) {
        let wanted: GuestBulkDirection = request == .restoreState ? .toGuest : .fromGuest
        guard let transfer = bulk, transfer.direction == wanted, transfer.connection != nil,
            transfer.failure == nil
        else {
            throw AviaryError(
                .invalidState, message: "The bulk channel is not open for \(request.rawValue).")
        }
        let bytes = try request.frame().encoded()
        guard helloOnControl, let connection = connections[.control] else {
            throw unavailable()
                ?? AviaryError(.invalidState, message: "The VM's guest agent is not connected.")
        }
        try await connection.write(bytes)
    }

    /// Writes one frame of a restore to the guest. Throws unless a transfer to the guest is
    /// open, after the guest sent anything on it, and when the write fails.
    public func writeBulk(_ frame: BulkFrame) async throws(AviaryError) {
        guard let transfer = bulk, transfer.direction == .toGuest,
            let connection = transfer.connection
        else {
            throw Self.bulkNotOpen
        }
        if let failure = transfer.failure { throw failure }
        let bytes = try frame.frame().encoded()
        try await connection.write(bytes)
        if let failure = transfer.failure { throw failure }
    }

    /// Writes raw bytes of a browser profile tar to the guest: the
    /// browser's transfer is a tar, not frames. Only on an open transfer to the guest.
    public func writeBulkRaw(_ bytes: [UInt8]) async throws(AviaryError) {
        guard let transfer = bulk, transfer.direction == .toGuest,
            let connection = transfer.connection
        else {
            throw Self.bulkNotOpen
        }
        if let failure = transfer.failure { throw failure }
        try await connection.write(bytes)
        if let failure = transfer.failure { throw failure }
    }

    /// Reads raw bytes of a browser profile tar from the guest; empty when the guest
    /// closed the connection. Only on an open transfer from the guest. The caller bounds the
    /// size.
    public func readBulkRaw() async throws(AviaryError) -> [UInt8] {
        guard let transfer = bulk, transfer.direction == .fromGuest,
            let connection = transfer.connection
        else {
            throw Self.bulkNotOpen
        }
        do {
            return try await connection.read(maxLength: Self.readChunk)
        } catch {
            throw AviaryError(.invalidState, message: "The bulk channel failed: \(error.message)")
        }
    }

    /// The next frame of a save from the guest, checked: its type, its length, its values, its
    /// order, the `persist` entries and the limits (`BulkReceiver`). After the
    /// end frame it waits for the guest to close the connection and returns nil; any byte that
    /// comes after the end frame is refused. A frame that breaks a rule is refused: the
    /// transfer fails, its connection closes, and the bulk channel is not opened again on this
    /// boot. One reader at a time.
    public func readBulk() async throws(AviaryError) -> BulkFrame? {
        guard let transfer = bulk, transfer.direction == .fromGuest,
            let connection = transfer.connection
        else {
            throw Self.bulkNotOpen
        }
        while true {
            if let failure = transfer.failure { throw failure }
            if transfer.ended, !transfer.pending.isEmpty {
                throw refuseBulk(transfer, "bytes came after the end frame")
            }
            if !transfer.ended {
                let frame: Frame?
                do {
                    frame = try transfer.decoder.next(from: &transfer.pending)
                } catch {
                    throw refuseBulk(transfer, error.message)
                }
                if let frame {
                    // The bulk channel does not draw on the VM's rate
                    // limiter, which the terminal shares. The transfer limits of `BulkLimits`
                    // and the transfer's time limit bound it.
                    let message: BulkFrame
                    do {
                        message = try BulkFrame.decode(frame)
                        try transfer.receiver.take(message)
                    } catch {
                        throw refuseBulk(transfer, error.message)
                    }
                    if case .end = message { transfer.ended = true }
                    return message
                }
            }
            let chunk: [UInt8]
            do {
                chunk = try await connection.read(maxLength: Self.readChunk)
            } catch {
                guard bulk === transfer else { throw Self.bulkNotOpen }
                throw AviaryError(
                    .invalidState, message: "The bulk channel failed: \(error.message)")
            }
            guard bulk === transfer else { throw Self.bulkNotOpen }
            if chunk.isEmpty {
                if transfer.ended { return nil }
                do {
                    try transfer.decoder.finish()
                    try transfer.receiver.finish()
                } catch {
                    throw AviaryError(
                        .invalidState, message: "The save ended early: \(error.message)")
                }
                throw AviaryError(.invalidState, message: "The save ended before its end frame.")
            }
            if transfer.ended { throw refuseBulk(transfer, "bytes came after the end frame") }
            transfer.pending.append(contentsOf: chunk)
        }
    }

    /// Ends the open transfer, if any, and closes its connection. A call that waits in
    /// `openBulk`, `writeBulk` or `readBulk` ends with an error.
    public func closeBulk() {
        endBulk()
    }

    private func endBulk() {
        guard let transfer = bulk else { return }
        bulk = nil
        transfer.watcher?.cancel()
        if let connection = transfer.connection {
            connection.close()
            handlers.record(.disconnected(.bulk))
        }
    }

    /// Reads the connection of a transfer to the guest. A byte from the guest is refused.
    private func watchToGuest(_ generation: Int, _ connection: any GuestConnection) async {
        let chunk = try? await connection.read(maxLength: 1)
        guard let transfer = bulk, transfer.generation == generation, let chunk, !chunk.isEmpty
        else { return }
        _ = refuseBulk(transfer, "the guest sent bytes on a transfer to the guest")
    }

    /// Fails the transfer for a broken rule and closes its connection. The bulk channel is not
    /// opened again on this boot, as for the other channels.
    private func refuseBulk(_ transfer: BulkTransfer, _ detail: String) -> AviaryError {
        let error = Self.refusal(.bulk, detail)
        if transfer.failure == nil {
            transfer.failure = error
            refusals[.bulk] = error.message
            handlers.record(.refused(.bulk, error.message))
            transfer.connection?.close()
        }
        return transfer.failure ?? error
    }

    private static let bulkNotOpen = AviaryError(
        .invalidState, message: "No transfer the host asked for is open on the bulk channel.")

    // MARK: Connecting

    private enum Ending {
        /// The guest closed the connection or it failed. The host connects again.
        case endOfStream
        /// The host refused what the guest sent. The channel stays closed.
        case refused(AviaryError)
        /// The guest's protocol is not accepted. Every channel stays closed.
        case incompatible
        /// `close()` was called.
        case closed
        /// The terminal channel delivered the agent's exit. It is not opened again.
        case completed
    }

    private func shouldConnect(_ port: GuestPort) -> Bool {
        !closed && incompatibleMessage == nil && refusals[port] == nil
    }

    private func runChannel(_ port: GuestPort) async {
        while shouldConnect(port) {
            let connection: any GuestConnection
            do {
                connection = try await connector.connect(to: port)
            } catch {
                guard await pause() else { return }
                continue
            }
            guard shouldConnect(port) else {
                connection.close()
                return
            }
            connections[port] = connection
            if port == .events { eventsConnections += 1 }
            handlers.record(.connected(port))

            let ending = await readLoop(port, connection, generation: instanceGeneration)
            if case .refused(let error) = ending {
                refusals[port] = error.message
                handlers.record(.refused(port, error.message))
                if port == .control { failHelloWaiters(error) }
                if port == .terminal { terminalReceiver?.terminalRefused(error.message) }
            }
            connection.close()
            connections[port] = nil
            if port == .control { helloOnControl = false }
            if port == .events { ingest.connectionEnded() }
            handlers.record(.disconnected(port))

            guard case .endOfStream = ending, await pause() else { return }
        }
    }

    /// Waits `connectRetry`. False when the channels closed meanwhile.
    private func pause() async -> Bool {
        do {
            try await clock.sleep(for: settings.connectRetry)
        } catch {
            return false
        }
        return !closed
    }

    private func readLoop(
        _ port: GuestPort, _ connection: any GuestConnection, generation: Int
    ) async -> Ending {
        var decoder = port == .terminal ? TerminalFrame.makeDecoder() : FrameDecoder()
        while !closed {
            let chunk: [UInt8]
            do {
                chunk = try await connection.read(maxLength: Self.readChunk)
            } catch {
                return closed ? .closed : .endOfStream
            }
            if closed { return .closed }
            if chunk.isEmpty {
                // A connection closed because the guest is incompatible may end inside a frame.
                if incompatibleMessage != nil { return .incompatible }
                // A stream that ends inside a frame is a disconnect, not a protocol
                // violation. The next connection has a fresh decoder, so nothing of the cut
                // frame carries over. A bad frame inside a live stream is still refused below.
                do {
                    try decoder.finish()
                } catch {
                    handlers.notice(.streamCutShort(port, error.message))
                }
                return .endOfStream
            }
            var input = chunk[...]
            while true {
                let frame: Frame?
                do {
                    frame = try decoder.next(from: &input)
                } catch {
                    return .refused(error)
                }
                guard let frame else { break }
                await throttle(port, bytes: frame.payload.count)
                if closed { return .closed }
                // An events connection of an earlier guest instance takes no more events.
                if port == .events, generation != instanceGeneration { return .endOfStream }
                do {
                    if let ending = try await handle(frame, on: port, connection) {
                        return ending
                    }
                } catch {
                    return .refused(error)
                }
            }
        }
        return .closed
    }

    /// Applies the VM's rate limit to one frame: waits while the VM is over it.
    private func throttle(_ port: GuestPort, bytes: Int) async {
        let wait = limiter.reserve(bytes: bytes, now: clock.now())
        guard wait > .zero else {
            if limiter.hasHeadroom { throttledPorts.remove(port) }
            return
        }
        if throttledPorts.insert(port).inserted { handlers.record(.rateLimited(port)) }
        try? await clock.sleep(for: wait)
    }

    // MARK: Messages

    private func handle(
        _ frame: Frame, on port: GuestPort, _ connection: any GuestConnection
    ) async throws(AviaryError) -> Ending? {
        switch port {
        case .control:
            return try handleControl(frame)
        case .events:
            try await handleEvent(frame, connection)
            return nil
        case .terminal:
            return try handleTerminal(frame)
        case .bulk:
            // The bulk channel is never read here: `readBulk` reads it during a save the host
            // asked for, and nothing else does.
            throw Self.refusal(port, "a bulk frame outside a transfer the host asked for")
        case .shell:
            // A shell's connection is read by its own `ShellRelay`, never here.
            throw Self.refusal(port, "a shell frame outside a shell the host opened")
        case .forward:
            // A forwarded connection is read by its own `PortRelay`, never here.
            throw Self.refusal(port, "a forward frame outside a connection the host opened")
        case .ssh:
            // The gate's connection carries raw SSH bytes and is read by its own relay.
            throw Self.refusal(port, "an ssh frame outside a connection the host opened")
        case .browser:
            // The browser channel is read by its own relay (`RunBrowser`), never here.
            throw Self.refusal(port, "a browser frame outside a connection the host opened")
        }
    }

    /// A frame from the guest on the terminal channel. A wrong direction, a bad length and a
    /// value out of range are refused; the decoder has already refused unknown types and
    /// payloads over the limit. Nothing reaches the receiver in those cases.
    private func handleTerminal(_ frame: Frame) throws(AviaryError) -> Ending? {
        guard kind == .run else {
            throw Self.refusal(.terminal, "a build VM has no terminal channel")
        }
        let terminalFrame = try TerminalFrame.decode(frame: frame, direction: .fromGuest)
        guard let terminalReceiver else {
            throw Self.refusal(.terminal, "no terminal is attached")
        }
        terminalReceiver.receive(terminalFrame)
        if case .exit = terminalFrame { return .completed }
        return nil
    }

    private func handleControl(_ frame: Frame) throws(AviaryError) -> Ending? {
        // The protocol number of the first message is checked before the strict
        // schema, so a newer guest whose hello has other fields is told to update, and an older
        // one to rebuild, instead of being refused as a broken guest.
        if !helloOnControl, frame.type == MessageFrameType.json,
            let number = GuestControlMessage.helloProtocolNumber(payload: frame.payload)
        {
            do {
                try GuestProtocol.check(number, current: settings.protocolCurrent)
            } catch {
                becomeIncompatible(error)
                return .incompatible
            }
        }
        let message = try GuestControlMessage.decode(
            frame: frame, protocolCurrent: settings.protocolCurrent)
        let now = clock.now()
        guard helloOnControl else {
            guard case .hello(let hello) = message else {
                throw Self.refusal(.control, "\(message.typeName) came before hello")
            }
            accept(hello, now: now)
            return nil
        }
        switch message {
        case .hello:
            throw Self.refusal(.control, "a second hello on one connection")
        case .heartbeat(let beat):
            heartbeat.record(beat, now: now)
            markResponding()
        case .siftReport:
            // Like a heartbeat, a Sift report is not numbered and
            // never kept by the guest, so it takes no answer number. Only a run VM of protocol 15
            // or newer sends one. A report the inbound buffer cannot take is dropped: it is
            // display data and must never end the connection.
            guard kind == .run else {
                throw Self.refusal(.control, "\(message.typeName) from a build VM")
            }
            guard (lastHello?.protocolNumber ?? 0) >= GuestProtocol.firstSiftProtocol else {
                throw Self.refusal(
                    .control, "\(message.typeName) from a guest of an older protocol")
            }
            // Reports use at most half of the buffer, so they never take the place of an answer.
            guard siftReportRoom.lets() else { return nil }
            siftReportRoom.saw(inboundContinuation.yield(message), limit: settings.inboundLimit)
        case .sshAgentRequest(let request):
            // A request of the agent socket goes to the run's relay. Like a Sift
            // report it takes no answer number, for the guest never keeps it.
            guard kind == .run,
                (lastHello?.protocolNumber ?? 0) >= GuestProtocol.firstSSHAgentProtocol
            else {
                throw Self.refusal(.control, "\(message.typeName) from a guest without the socket")
            }
            // A request the inbound buffer cannot take is answered failure at once.
            guard siftReportRoom.lets() else {
                Task { try? await self.send(.sshAgentReply(GuestSSHAgentReply(id: request.id))) }
                return nil
            }
            siftReportRoom.saw(inboundContinuation.yield(message), limit: settings.inboundLimit)
        case .ready, .status, .stepResult, .manifest, .agentExited, .flushed, .contextListed,
            .contextData, .sessionCleaned, .permissionMode, .accessRequest, .containers,
            .containerLog:
            // `sessionCleaned` is the answer of an image session, which is not a run VM.
            if kind == .run, case .sessionCleaned = message {
                throw Self.refusal(.control, "\(message.typeName) from a run VM")
            }
            // A guest that said it speaks a protocol older than
            // `permissionMode` cannot send one; such a message breaks its own hello.
            if case .permissionMode = message,
                (lastHello?.protocolNumber ?? 0) < GuestProtocol.firstPermissionModeProtocol
            {
                throw Self.refusal(
                    .control, "\(message.typeName) from a guest of an older protocol")
            }
            // `accessRequest` exists from protocol 9 on, likewise.
            if case .accessRequest = message,
                (lastHello?.protocolNumber ?? 0) < GuestProtocol.firstAccessRequestProtocol
            {
                throw Self.refusal(
                    .control, "\(message.typeName) from a guest of an older protocol")
            }
            // The container frames exist from protocol 10 on, likewise.
            switch message {
            case .containers, .containerLog:
                if (lastHello?.protocolNumber ?? 0) < GuestProtocol.firstContainersProtocol {
                    throw Self.refusal(
                        .control, "\(message.typeName) from a guest of an older protocol")
                }
            default: break
            }
            // `agentExited`, `flushed` and the context answers are answers of a run VM. A
            // build VM has no agent, no checkpoint and no context entries. A run VM's context
            // answers are numbered like every answer and go to `inbound`, where the run's
            // reader hands them to its context gate, which drops any answer
            // to no pending request.
            if kind != .run {
                switch message {
                case .agentExited, .flushed, .contextListed, .contextData, .permissionMode,
                    .accessRequest, .containers, .containerLog:
                    throw Self.refusal(.control, "\(message.typeName) from a build VM")
                default: break
                }
            }
            // The guest numbers its answers and sends again, after a reconnect, those
            // it has no sign the host read. One the host already passed on is dropped here.
            let number = nextAnswerNumber
            nextAnswerNumber += 1
            guard number > answersReceived else { return nil }
            if number > answersReceived + 1 {
                handlers.notice(.answersLost((answersReceived + 1)...(number - 1)))
            }
            answersReceived = number
            let result = inboundContinuation.yield(message)
            siftReportRoom.saw(result, limit: settings.inboundLimit)
            if case .dropped = result {
                throw Self.refusal(
                    .control,
                    "more than \(settings.inboundLimit) messages that the host has not read yet")
            }
        }
        return nil
    }

    private func accept(_ hello: GuestHello, now: Duration) {
        if let previous = lastHello, previous.guestInstanceId != hello.guestInstanceId {
            guestRestarted(previous: previous, current: hello)
        } else if lastHello == nil {
            answersReceived = hello.nextAnswer - 1
        } else if hello.nextAnswer > answersReceived + 1 {
            // The guest dropped answers it could not keep while no connection was open.
            handlers.notice(.answersLost((answersReceived + 1)...(hello.nextAnswer - 1)))
            answersReceived = hello.nextAnswer - 1
        }
        nextAnswerNumber = hello.nextAnswer
        lastHello = hello
        helloOnControl = true
        heartbeat.reset(now: now)
        handlers.record(.hello(hello))
        markResponding()
        let waiters = helloWaiters
        helloWaiters = [:]
        for waiter in waiters.values { waiter.resume(returning: .success(hello)) }
    }

    /// A new run of the guest agent within one boot. Its events start again from
    /// sequence number 1 and its answers from 1, so the host's state for both starts again.
    /// The events connection, which belongs to the run that ended, is closed; its events are
    /// not read any more. The guest sends again every event the host has not acknowledged.
    ///
    /// Events that the new run sent on an events connection before its hello
    /// arrived on the control channel are read with the old run's state. The guest sends
    /// events only while it runs a step, which needs a host message after the hello, so none
    /// can come before it.
    private func guestRestarted(previous: GuestHello, current: GuestHello) {
        handlers.notice(.guestRestarted(previous: previous, current: current))
        instanceGeneration += 1
        ackTask?.cancel()
        ackTask = nil
        ingest = EventIngest(ackEvery: settings.ackEvery, ackInterval: settings.ackInterval)
        connections[.events]?.close()
        answersReceived = current.nextAnswer - 1
    }

    private func becomeIncompatible(_ error: AviaryError) {
        incompatibleMessage = error.message
        handlers.record(.incompatibleGuest(error.message))
        failHelloWaiters(error)
        // The guest waits for an image rebuild: every channel closes and stays closed.
        for connection in connections.values { connection.close() }
    }

    private func handleEvent(
        _ frame: Frame, _ connection: any GuestConnection
    ) async throws(AviaryError) {
        let event = try GuestEventMessage.decode(frame: frame)
        let receipt = ingest.receive(sequence: event.sequence, now: clock.now())
        switch receipt.outcome {
        case .duplicate:
            break
        case .accepted:
            deliver(event)
        case .acceptedAfterGap(let missing):
            handlers.record(.eventGap(missing))
            handlers.eventGap(missing)
            deliver(event)
        }
        if let acknowledgement = receipt.acknowledgement {
            await send(acknowledgement, on: connection)
        }
        if receipt.startsTimer { scheduleAcknowledgement() }
    }

    private func deliver(_ event: GuestEventMessage) {
        switch event.body {
        case .stepOutput(let output):
            handlers.stepOutput(output)
        }
    }

    private func scheduleAcknowledgement() {
        ackTask?.cancel()
        let clock = self.clock
        ackTask = Task {
            while let deadline = await self.pendingAcknowledgementDeadline() {
                let wait = deadline - clock.now()
                if wait > .zero {
                    do {
                        try await clock.sleep(for: wait)
                    } catch {
                        return
                    }
                }
                if await self.sendAcknowledgementIfDue() { return }
            }
        }
    }

    private func pendingAcknowledgementDeadline() -> Duration? {
        closed ? nil : ingest.ackDeadline
    }

    /// Sends the timed acknowledgement when it is due. True when nothing is left to wait for.
    private func sendAcknowledgementIfDue() async -> Bool {
        guard !closed, let connection = connections[.events] else { return true }
        guard let acknowledgement = ingest.acknowledgementIfDue(now: clock.now()) else {
            return ingest.ackDeadline == nil
        }
        await send(acknowledgement, on: connection)
        return true
    }

    /// A failed write is not handled here: the read side of the same connection ends too.
    private func send(_ acknowledgement: EventAcknowledgement, on connection: any GuestConnection)
        async
    {
        guard let frame = try? acknowledgement.frame() else { return }
        try? await connection.write(frame.encoded())
    }

    // MARK: Response

    private func monitor() async {
        while !closed {
            do {
                try await clock.sleep(for: settings.monitorInterval)
            } catch {
                return
            }
            checkResponse()
        }
    }

    private func checkResponse() {
        guard !closed, incompatibleMessage == nil, let startedAt else { return }
        if case .noResponse = response { return }
        let now = clock.now()
        if lastHello == nil {
            if now - startedAt >= settings.helloWait { reportNoResponse(.noHello) }
        } else if heartbeat.isSilent(now: now, silence: settings.heartbeatSilence) {
            reportNoResponse(.heartbeatSilent)
        }
    }

    /// Only a report: nothing here can stop the VM.
    private func reportNoResponse(_ reason: NoResponseReason) {
        response = .noResponse(reason)
        handlers.record(.noResponse(reason))
    }

    private func markResponding() {
        if case .noResponse = response { handlers.record(.responding) }
        response = .responding
    }

    // MARK: Waiters and errors

    private func unavailable() -> AviaryError? {
        if closed {
            return AviaryError(.invalidState, message: "The guest channels are closed.")
        }
        if let incompatibleMessage {
            return AviaryError(.invalidState, message: incompatibleMessage)
        }
        if let refusal = refusals[.control] {
            return AviaryError(.invalidState, message: refusal)
        }
        return nil
    }

    private func failHelloWaiters(_ error: AviaryError) {
        let waiters = helloWaiters
        helloWaiters = [:]
        for waiter in waiters.values { waiter.resume(returning: .failure(error)) }
    }

    private func cancelWaiter(_ id: Int) {
        helloWaiters.removeValue(forKey: id)?.resume(
            returning: .failure(AviaryError(.invalidState, message: "The wait was cancelled.")))
    }

    private static func refusal(_ port: GuestPort, _ detail: String) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "Refused a vsock message on port \(port.rawValue): \(detail).")
    }
}

/// The direction of a transfer on the bulk channel: `.toGuest` for a restore, `.fromGuest` for
/// a save.
public enum GuestBulkDirection: Sendable, Equatable {
    case toGuest
    case fromGuest
}

/// One open transfer on the bulk channel. Only the `GuestChannels` actor touches it.
private final class BulkTransfer {
    let generation: Int
    let direction: GuestBulkDirection
    var connection: (any GuestConnection)?
    var decoder = BulkFrame.makeDecoder()
    var receiver: BulkReceiver
    var pending = ArraySlice<UInt8>()
    var ended = false
    var failure: AviaryError?
    var watcher: Task<Void, Never>?

    init(generation: Int, direction: GuestBulkDirection, persist: [String]) {
        self.generation = generation
        self.direction = direction
        receiver = BulkReceiver(persist: persist)
    }
}
