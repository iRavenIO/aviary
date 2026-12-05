import AviaryKit
import Darwin
import Foundation
import Synchronization

@testable import AviaryTelemetry

// A fake guest for the channel tests: each connection is a Unix stream socket pair in place of
// a vsock connection. The host side gets one end as a `FileDescriptorConnection`; the test
// plays the guest on the other end with blocking calls and timeouts.

/// The guest's end of one connection.
final class GuestEnd: Sendable {
    let descriptor: Int32
    private let reader: Mutex<Reader>

    private struct Reader {
        var decoder: FrameDecoder
        var pending: [UInt8] = []
    }

    /// `terminal` makes the reader accept the frame types of the terminal channel.
    init(descriptor: Int32, terminal: Bool = false) {
        self.descriptor = descriptor
        reader = Mutex(Reader(decoder: terminal ? TerminalFrame.makeDecoder() : FrameDecoder()))
        var on: Int32 = 1
        _ = setsockopt(
            descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit {
        Darwin.close(descriptor)
    }

    /// Writes every byte. False when the host end has gone.
    @discardableResult
    func send(bytes: [UInt8]) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes {
                Darwin.write(descriptor, $0.baseAddress! + offset, bytes.count - offset)
            }
            if count < 0 {
                if errno == EINTR { continue }
                return false
            }
            offset += count
        }
        return true
    }

    @discardableResult
    func send(_ message: GuestControlMessage) throws -> Bool {
        send(bytes: try message.frame().encoded())
    }

    @discardableResult
    func send(_ events: [GuestEventMessage]) throws -> Bool {
        var bytes: [UInt8] = []
        for event in events { bytes += try event.frame().encoded() }
        return send(bytes: bytes)
    }

    /// The next frame from the host, or `nil` at the end of the stream or after `timeout`.
    func readFrame(timeout: Double = testWait) async -> Frame? {
        await onOwnThread { self.blockingReadFrame(timeout: timeout) }
    }

    /// `readFrame` for a caller that already runs on a thread of its own.
    func blockingReadFrame(timeout: Double = testWait) -> Frame? {
        let deadline = ContinuousClock.now + .seconds(timeout)
        return reader.withLock { state -> Frame? in
            while true {
                var input = state.pending[...]
                let frame = try? state.decoder.next(from: &input)
                state.pending = Array(input)
                if let frame { return frame }
                guard let chunk = readChunk(until: deadline), !chunk.isEmpty else { return nil }
                state.pending += chunk
            }
        }
    }

    /// The next acknowledgement from the host.
    func readAcknowledgement(timeout: Double = testWait) async -> EventAcknowledgement? {
        guard let frame = await readFrame(timeout: timeout) else { return nil }
        return try? EventAcknowledgement.decode(frame: frame)
    }

    /// True when the host closes its end within `timeout`. Data before the end is dropped.
    func waitForEndOfStream(timeout: Double = testWait) async -> Bool {
        await onOwnThread { self.blockingWaitForEndOfStream(timeout: timeout) }
    }

    func blockingWaitForEndOfStream(timeout: Double = testWait) -> Bool {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while true {
            guard let chunk = readChunk(until: deadline) else { return false }
            if chunk.isEmpty { return true }
        }
    }

    /// True when the host keeps its end open for `seconds`, with nothing to read.
    func staysOpen(for seconds: Double) async -> Bool {
        await onOwnThread { self.blockingStaysOpen(for: seconds) }
    }

    func blockingStaysOpen(for seconds: Double) -> Bool {
        var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&poller, 1, Int32(seconds * 1000))
        if ready == 0 { return true }
        var byte: UInt8 = 0
        return recv(descriptor, &byte, 1, MSG_PEEK) > 0
    }

    func shutDown() {
        _ = shutdown(descriptor, SHUT_RDWR)
    }

    /// One read. `nil` after the deadline, an empty array at the end of the stream.
    private func readChunk(until deadline: ContinuousClock.Instant) -> [UInt8]? {
        while true {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { return nil }
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let milliseconds = Int32(max(1, left.components.seconds * 1000 + 1))
            let ready = poll(&poller, 1, min(milliseconds, 100))
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                return []
            }
            var buffer = [UInt8](repeating: 0, count: 65_536)
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                return []
            }
            return Array(buffer.prefix(count))
        }
    }
}

/// A socket pair: the host's end as a connection, the guest's end for the test.
func makeSocketPair(terminal: Bool = false) -> (host: FileDescriptorConnection, guest: GuestEnd) {
    var descriptors: [Int32] = [-1, -1]
    let result = socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors)
    precondition(result == 0, "socketpair failed")
    return (
        FileDescriptorConnection(adopting: descriptors[0]),
        GuestEnd(descriptor: descriptors[1], terminal: terminal)
    )
}

/// A connector that hands out socket pairs on the ports where the fake guest listens.
final class TestConnector: GuestConnector {
    private struct State {
        var listening: Set<GuestPort>
        var attempts: [GuestPort: Int] = [:]
        var connections: [GuestPort: Int] = [:]
        var open: [GuestPort: Int] = [:]
        var overlapped = false
        var guests: [GuestPort: [GuestEnd]] = [:]
    }

    private let state: Mutex<State>

    init(listening: Set<GuestPort> = [.control, .events]) {
        state = Mutex(State(listening: listening))
    }

    func listen(_ port: GuestPort) {
        state.withLock { _ = $0.listening.insert(port) }
    }

    func stopListening(_ port: GuestPort) {
        state.withLock { _ = $0.listening.remove(port) }
    }

    /// Calls of `connect`, refused ones included.
    func attempts(_ port: GuestPort) -> Int {
        state.withLock { $0.attempts[port, default: 0] }
    }

    /// Connections handed out.
    func connections(_ port: GuestPort) -> Int {
        state.withLock { $0.connections[port, default: 0] }
    }

    /// True when the host ever held two connections to one port at once.
    var overlapped: Bool {
        state.withLock { $0.overlapped }
    }

    func connect(to port: GuestPort) async throws(AviaryError) -> any GuestConnection {
        let listening = state.withLock { state -> Bool in
            state.attempts[port, default: 0] += 1
            return state.listening.contains(port)
        }
        guard listening else {
            throw AviaryError(.invalidState, message: "Nothing listens on \(port.rawValue).")
        }
        let (host, guest) = makeSocketPair(terminal: port == .terminal || port == .shell)
        state.withLock { state in
            state.connections[port, default: 0] += 1
            state.open[port, default: 0] += 1
            if state.open[port, default: 0] > 1 { state.overlapped = true }
            state.guests[port, default: []].append(guest)
        }
        return TrackedConnection(inner: host) { [weak self] in
            self?.state.withLock { $0.open[port, default: 0] -= 1 }
        }
    }

    /// The guest's end of the next connection to `port`, waiting up to `timeout`.
    func nextGuest(_ port: GuestPort, timeout: Double = testWait) async -> GuestEnd? {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while ContinuousClock.now < deadline {
            let guest = state.withLock { state -> GuestEnd? in
                guard var list = state.guests[port], !list.isEmpty else { return nil }
                let first = list.removeFirst()
                state.guests[port] = list
                return first
            }
            if let guest { return guest }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return nil
    }
}

/// Counts a connection as closed once.
final class TrackedConnection: GuestConnection {
    private let inner: FileDescriptorConnection
    private let onClose: @Sendable () -> Void
    private let closed = Mutex(false)

    init(inner: FileDescriptorConnection, onClose: @escaping @Sendable () -> Void) {
        self.inner = inner
        self.onClose = onClose
    }

    func read(maxLength: Int) async throws(AviaryError) -> [UInt8] {
        try await inner.read(maxLength: maxLength)
    }

    func write(_ bytes: [UInt8]) async throws(AviaryError) {
        try await inner.write(bytes)
    }

    func close() {
        let first = closed.withLock { (isClosed: inout Bool) -> Bool in
            defer { isClosed = true }
            return !isClosed
        }
        if first { onClose() }
        inner.close()
    }
}

/// Collects what the channels report.
final class Recorder: Sendable {
    private struct State {
        var records: [GuestChannelRecord] = []
        var outputs: [StepOutput] = []
        var gaps: [ClosedRange<Int>] = []
        var notices: [GuestChannelNotice] = []
        var noResponseAt: ContinuousClock.Instant?
    }

    private let state = Mutex(State())

    var handlers: GuestChannelHandlers {
        GuestChannelHandlers(
            record: { record in
                self.state.withLock { state in
                    state.records.append(record)
                    if case .noResponse = record, state.noResponseAt == nil {
                        state.noResponseAt = .now
                    }
                }
            },
            stepOutput: { output in self.state.withLock { $0.outputs.append(output) } },
            eventGap: { gap in self.state.withLock { $0.gaps.append(gap) } },
            notice: { notice in self.state.withLock { $0.notices.append(notice) } })
    }

    var records: [GuestChannelRecord] { state.withLock { $0.records } }
    var outputs: [StepOutput] { state.withLock { $0.outputs } }
    var gaps: [ClosedRange<Int>] { state.withLock { $0.gaps } }
    var notices: [GuestChannelNotice] { state.withLock { $0.notices } }
    var noResponseAt: ContinuousClock.Instant? { state.withLock { $0.noResponseAt } }

    func contains(_ record: GuestChannelRecord) -> Bool {
        records.contains(record)
    }

    func refusal(on port: GuestPort) -> String? {
        for record in records {
            if case .refused(let refusedPort, let message) = record, refusedPort == port {
                return message
            }
        }
        return nil
    }
}

/// A clock that moves only when the test says so.
final class ManualClock: TelemetryClock {
    private struct Sleeper {
        var deadline: Duration
        var continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now: Duration = .seconds(1_000)
        var sleepers: [Int: Sleeper] = [:]
        var cancelled: Set<Int> = []
        var nextID = 0
    }

    private let state = Mutex(State())

    func now() -> Duration {
        state.withLock { $0.now }
    }

    var sleeperCount: Int {
        state.withLock { $0.sleepers.count }
    }

    func sleep(for duration: Duration) async throws {
        let id = state.withLock { state -> Int in
            defer { state.nextID += 1 }
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                let outcome = state.withLock { state -> Bool? in
                    if state.cancelled.contains(id) { return false }
                    if duration <= .zero { return true }
                    state.sleepers[id] = Sleeper(
                        deadline: state.now + duration, continuation: continuation)
                    return nil
                }
                switch outcome {
                case true?: continuation.resume()
                case false?: continuation.resume(throwing: CancellationError())
                case nil: break
                }
            }
        } onCancel: {
            let sleeper = state.withLock { state -> Sleeper? in
                if let sleeper = state.sleepers.removeValue(forKey: id) { return sleeper }
                state.cancelled.insert(id)
                return nil
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state -> [Sleeper] in
            state.now += duration
            let now = state.now
            let ids = state.sleepers.filter { $0.value.deadline <= now }.map(\.key)
            return ids.compactMap { state.sleepers.removeValue(forKey: $0) }
        }
        for sleeper in due { sleeper.continuation.resume() }
    }
}

/// Polls `condition` until it holds or `timeout` seconds pass.
func eventually(
    timeout: Double = testWait, _ condition: @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(timeout)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

/// Test values.
enum Fixture {
    static func hello(
        protocolNumber: Int = GuestProtocol.current, instance: String = "run1",
        nextAnswer: Int = 1
    ) -> GuestHello {
        GuestHello(
            protocolNumber: protocolNumber, guestVersion: "0.1.0+0123456789ab",
            os: "Ubuntu 24.04.3 LTS", bootTime: 1_763_600_000_000_000, imageId: "img_test",
            guestInstanceId: instance, nextAnswer: nextAnswer)
    }

    static func output(_ sequence: Int, text: String, index: Int = 0) -> GuestEventMessage {
        GuestEventMessage(
            sequence: sequence,
            body: .stepOutput(StepOutput(index: index, stream: .stdout, data: Array(text.utf8))))
    }

    static func output(_ sequence: Int, index: Int = 0) -> GuestEventMessage {
        GuestEventMessage(
            sequence: sequence,
            body: .stepOutput(
                StepOutput(index: index, stream: .stdout, data: Array("line \(sequence)\n".utf8))))
    }

    /// Settings with short pauses, so the tests run fast on the real clock.
    static func fastSettings(
        helloWait: Duration = .seconds(60),
        heartbeatSilence: Duration = .seconds(30),
        rateLimit: RateLimit = .perVM,
        protocolCurrent: Int = GuestProtocol.current,
        terminalOpenWait: Duration = .milliseconds(200)
    ) -> GuestChannelSettings {
        GuestChannelSettings(
            helloWait: helloWait, heartbeatSilence: heartbeatSilence,
            monitorInterval: .milliseconds(10), connectRetry: .milliseconds(10),
            rateLimit: rateLimit, protocolCurrent: protocolCurrent,
            terminalOpenWait: terminalOpenWait)
    }
}

/// Reads the channels' inbound stream in the background, so a test can wait for the next message
/// with a time limit: a message that never comes fails the test instead of hanging it.
final class Inbound: Sendable {
    private struct State {
        var messages: [GuestControlMessage] = []
        var taken = 0
    }

    /// Holds the state apart, since a `Mutex` cannot be captured by the reading task.
    private final class Box: Sendable {
        let state = Mutex(State())
    }

    private let box = Box()
    private let task: Task<Void, Never>

    init(_ channels: GuestChannels) {
        let box = self.box
        task = Task {
            for await message in channels.inbound {
                box.state.withLock { $0.messages.append(message) }
            }
        }
    }

    deinit {
        task.cancel()
    }

    /// The next message not yet taken, or `nil` after `timeout` seconds.
    func next(timeout: Double = testWait) async -> GuestControlMessage? {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while true {
            let message = box.state.withLock { state -> GuestControlMessage? in
                guard state.taken < state.messages.count else { return nil }
                defer { state.taken += 1 }
                return state.messages[state.taken]
            }
            if let message { return message }
            guard ContinuousClock.now < deadline else { return nil }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
}

/// Runs blocking work on a thread of its own. A test that waits in `poll` on a thread of the
/// shared pool takes that thread from the code under test; with many tests at once the pool
/// runs dry and every wait runs out.
func onOwnThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread { continuation.resume(returning: work()) }
    }
}

/// How long a test waits for something that must happen. A wait ends as soon as the thing
/// happened, so a long limit costs nothing in a passing run; it only keeps a loaded Mac from
/// failing a test that is right.
let testWait: Double = 60
