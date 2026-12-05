import AviaryKit
import Darwin
import Dispatch
import Synchronization

// Port forwarding on the Mac (ruling M1 of M5 wave 13).
//
// For each forwarded port of a run the daemon listens on 127.0.0.1 and ::1 at the Mac port, never
// on the wildcard address. Each accepted connection gets a new connection to the guest's forward
// port 1018 (`GuestChannels.openPortForward`), and the bytes are relayed both ways with
// half-close. Nothing of a forwarded connection is logged or recorded: only the states of the
// listeners go out, as `PortForwardState` events.
//
// Descriptors are made close-on-exec right after `socket` and `accept`. Darwin has no
// `SOCK_CLOEXEC` and no `accept4`, so a child spawned in that gap could inherit one; every spawn
// of aviaryd that passes descriptors sets `POSIX_SPAWN_CLOEXEC_DEFAULT` (`DiffProcess`,
// `HelperSupervisor`), which closes them in the child anyway.

/// One forwarded port of a run: the Mac port the daemon listens on and the guest TCP port it
/// reaches inside the VM.
public struct PortForwardEntry: Sendable, Equatable, Hashable {
    public var macPort: Int
    public var guestPort: Int

    public init(macPort: Int, guestPort: Int) {
        self.macPort = macPort
        self.guestPort = guestPort
    }
}

/// Opens one forwarded connection in the guest. The real form is `GuestChannels`.
public protocol PortForwardOpening: Sendable {
    func openPortForward(guestPort: Int) async throws(AviaryError) -> any GuestConnection
}

extension GuestChannels: PortForwardOpening {}

/// The listeners and relays of one run's forwarded ports.
///
/// `open()` binds the listeners and `close()` closes them and every forwarded connection; both
/// may be called again (standby closes, resume opens). After `close()` returns no listener
/// descriptor is open; a relay's descriptors are handed back once its pumps see the close.
public final class PortRelay: Sendable {
    /// The most forwarded connections open at once for one run, over all its ports. One more
    /// is closed at once. Spec is silent: 32, the guest's `MaxForwards`.
    public static let connectionLimit = 32
    /// The size of one relayed read.
    static let chunk = 64 * 1024
    /// The listen backlog. Spec is silent.
    static let backlog: Int32 = 16
    /// Spec is silent: how long the in-use probe waits for its connect, in milliseconds. No
    /// answer in that time counts as in use.
    static let probeWait: Int32 = 2000
    /// Spec is silent: how long the accept loop rests when the daemon is out of descriptors,
    /// like the guest's accept loop.
    static let acceptRest: DispatchTimeInterval = .milliseconds(100)

    /// One `accept(2)`: the new descriptor, or -1 and the error.
    typealias Accept = @Sendable (Int32) -> (descriptor: Int32, error: Int32)

    public let runId: String
    public let entries: [PortForwardEntry]
    private let guestProtocol: Int?
    private let opener: (any PortForwardOpening)?
    private let emit: @Sendable (PortForwardState) -> Void
    private let limit: Int
    private let accept: Accept
    /// For tests: runs on the accept queue after a connection is accepted, before it is admitted.
    private let beforeAdmit: (@Sendable () -> Void)?
    /// For tests: runs at the start of `open()`, before its first lock.
    private let beforeOpen: (@Sendable () async -> Void)?
    /// For tests: runs on the bind queue just before an entry is bound.
    private let beforeBind: (@Sendable (PortForwardEntry) -> Void)?
    /// Accepts and the listeners' cancel handlers.
    let queue = DispatchQueue(label: "aviary.port-relay.accept")
    /// The binds and the in-use probes: blocking calls, kept off the caller's thread.
    private let bindQueue = DispatchQueue(label: "aviary.port-relay.bind")
    private let state = Mutex(RelayState())

    private struct Forwarded: Sendable {
        /// The Mac side, then the guest side once it is open.
        var sides: [any GuestConnection]
        var task: Task<Void, Never>?
    }

    private struct RelayState {
        var open = false
        /// Set by the final close (`close(final: true)`); no open runs after it (review 3, B-M1).
        var ended = false
        /// Grows with every open and close; a bind of an older open keeps nothing.
        var generation = 0
        var listeners: [ListenerSocket] = []
        var listening: [PortForwardEntry] = []
        var connections: [Int: Forwarded] = [:]
        var nextConnection = 0
        /// The close under way; another `close()` or `open()` waits for it.
        var closing: (number: Int, task: Task<Void, Never>)?
        var closes = 0
        var closeJoins = 0
        var acceptRests = 0
    }

    /// - Parameters:
    ///   - guestProtocol: the protocol of the guest's hello; below 5 (or nil) forwards nothing
    ///     and reports each port `failed`.
    ///   - opener: the run's guest channels; nil forwards nothing, like an older guest.
    ///   - emit: takes each state, in order. Called on the relay's own queues or tasks.
    public convenience init(
        runId: String, entries: [PortForwardEntry], guestProtocol: Int?,
        opener: (any PortForwardOpening)?,
        connectionLimit: Int = PortRelay.connectionLimit,
        emit: @escaping @Sendable (PortForwardState) -> Void
    ) {
        self.init(
            runId: runId, entries: entries, guestProtocol: guestProtocol, opener: opener,
            connectionLimit: connectionLimit, accept: PortRelay.systemAccept, beforeAdmit: nil,
            emit: emit)
    }

    init(
        runId: String, entries: [PortForwardEntry], guestProtocol: Int?,
        opener: (any PortForwardOpening)?, connectionLimit: Int, accept: @escaping Accept,
        beforeAdmit: (@Sendable () -> Void)?,
        beforeOpen: (@Sendable () async -> Void)? = nil,
        beforeBind: (@Sendable (PortForwardEntry) -> Void)? = nil,
        emit: @escaping @Sendable (PortForwardState) -> Void
    ) {
        self.runId = runId
        self.entries = entries
        self.guestProtocol = guestProtocol
        self.opener = opener
        self.limit = connectionLimit
        self.accept = accept
        self.beforeAdmit = beforeAdmit
        self.beforeOpen = beforeOpen
        self.beforeBind = beforeBind
        self.emit = emit
    }

    static let systemAccept: Accept = { listener in
        let fd = Darwin.accept(listener, nil, nil)
        return (fd, fd < 0 ? errno : 0)
    }

    private func send(_ entry: PortForwardEntry, _ s: PortForwardState.State, _ reason: String = "")
    {
        emit(
            PortForwardState(
                runId: runId, macPort: entry.macPort, guestPort: entry.guestPort, state: s,
                reason: String(
                    decoding: reason.utf8.prefix(PortForwardState.maxReasonBytes), as: UTF8.self)))
    }

    /// Opens the listeners. Does nothing while they are open, and nothing at all after the final
    /// close. A close under way finishes first. The binds and probes run on the relay's own
    /// queue, never on the caller's thread.
    public func open() async {
        await beforeOpen?()
        if let closing = state.withLock({ $0.closing?.task }) { await closing.value }
        // Review 3, B-M1: a final close may come before this lock (the caller's actor is free
        // while `open()` waits to run). `ended` is checked under the lock that sets `open`, so
        // such a close is never undone.
        let generation = state.withLock { s -> Int? in
            guard !s.open, !s.ended else { return nil }
            s.open = true
            s.generation += 1
            return s.generation
        }
        guard let generation, !entries.isEmpty else { return }
        guard let opener, let guestProtocol,
            guestProtocol >= GuestProtocol.firstPortForwardProtocol
        else {
            for entry in entries { send(entry, .failed, GuestProtocol.noPortForwardMessage) }
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            bindQueue.async {
                self.bindAll(generation, opener: opener)
                continuation.resume()
            }
        }
    }

    /// Whether the open of `generation` still holds: no close came since.
    private func current(_ s: RelayState, _ generation: Int) -> Bool {
        s.open && s.generation == generation
    }

    /// Sends a state of the open of `generation`, under the lock, unless a close came since.
    /// Returns false when it did (review 3, B-L1).
    private func sendIfCurrent(
        _ generation: Int, _ entry: PortForwardEntry, _ kind: PortForwardState.State,
        _ reason: String
    ) -> Bool {
        state.withLock { s in
            guard current(s, generation) else { return false }
            send(entry, kind, reason)
            return true
        }
    }

    private func bindAll(_ generation: Int, opener: any PortForwardOpening) {
        for entry in entries {
            // Review 3, B-L1: a close since the last entry stops the loop; it binds no more.
            guard state.withLock({ current($0, generation) }) else { return }
            beforeBind?(entry)
            let v4: ListenerSocket
            switch Self.bind(family: AF_INET, port: entry.macPort) {
            case .inUse:
                let reason = "Another program on the Mac uses the port."
                guard sendIfCurrent(generation, entry, .inUse, reason) else { return }
                continue
            case .failed(let why):
                let reason = "The port could not be opened on the Mac: \(why)."
                guard sendIfCurrent(generation, entry, .failed, reason) else { return }
                continue
            case .bound(let fd):
                v4 = ListenerSocket(descriptor: fd, family: AF_INET)
            }
            // Spec is silent: 127.0.0.1 decides the state. A ::1 that cannot be bound (no IPv6
            // loopback, or another program holds it) leaves the port listening on 127.0.0.1 only.
            var sockets = [v4]
            var reason = ""
            if case .bound(let fd) = Self.bind(family: AF_INET6, port: entry.macPort) {
                sockets.append(ListenerSocket(descriptor: fd, family: AF_INET6))
            } else {
                reason = "Listening on 127.0.0.1 only; ::1 could not be bound."
            }
            // One lock for the check, the sources and the state: a close either finds these
            // listeners with their sources, or this open finds it closed and keeps nothing. The
            // state goes out inside it, so `listening` always comes before its `closed`.
            let kept = state.withLock { s -> Bool in
                guard current(s, generation) else { return false }
                s.listeners += sockets
                s.listening.append(entry)
                for socket in sockets { start(socket, entry: entry, opener: opener) }
                send(entry, .listening, reason)
                return true
            }
            guard kept else {
                for socket in sockets { _ = Darwin.close(socket.descriptor) }
                return
            }
        }
    }

    /// Closes the listeners and every forwarded connection, and sends `closed` for each port
    /// that was listening. Returns once every listener descriptor is closed and every `closed`
    /// is sent; a second call while one is under way waits for that one. A final close (the
    /// run's end) also ends the relay: no later or pending `open()` binds again.
    public func close(final: Bool = false) async {
        let task = state.withLock { s -> Task<Void, Never> in
            if final { s.ended = true }
            if let closing = s.closing {
                s.closeJoins += 1
                return closing.task
            }
            let listeners = s.listeners
            let listening = s.listening
            let connections = Array(s.connections.values)
            s.open = false
            s.generation += 1
            s.listeners = []
            s.listening = []
            s.connections = [:]
            s.closes += 1
            let number = s.closes
            let task = Task {
                await self.finishClose(listeners, listening, connections)
                self.state.withLock { if $0.closing?.number == number { $0.closing = nil } }
            }
            s.closing = (number, task)
            return task
        }
        await task.value
    }

    private func finishClose(
        _ listeners: [ListenerSocket], _ listening: [PortForwardEntry], _ connections: [Forwarded]
    ) async {
        for forwarded in connections {
            for side in forwarded.sides { side.close() }
            // Ends an open still waiting for the guest's answer.
            forwarded.task?.cancel()
        }
        let done = DispatchGroup()
        for socket in listeners { socket.cancel(in: done) }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            done.notify(queue: .global()) { continuation.resume() }
        }
        for entry in listening { send(entry, .closed) }
    }

    // MARK: Accepting

    /// Runs inside the state lock: the source exists before any close can see the listener.
    private func start(
        _ socket: ListenerSocket, entry: PortForwardEntry, opener: any PortForwardOpening
    ) {
        let source = DispatchSource.makeReadSource(fileDescriptor: socket.descriptor, queue: queue)
        source.setEventHandler { [weak self, weak socket] in
            guard let self, let socket else { return }
            self.acceptAll(socket, entry: entry, opener: opener)
        }
        socket.attach(source)
        source.resume()
    }

    private func acceptAll(
        _ listener: ListenerSocket, entry: PortForwardEntry, opener: any PortForwardOpening
    ) {
        while true {
            let (fd, error) = accept(listener.descriptor)
            if fd < 0 {
                if error == EINTR { continue }
                if error == EMFILE || error == ENFILE {
                    // The connection stays queued and the source would fire again at once:
                    // rest instead of spinning until descriptors free up.
                    if listener.rest(for: Self.acceptRest, on: queue) {
                        state.withLock { $0.acceptRests += 1 }
                    }
                }
                return  // EAGAIN: nothing more now; any other error: the next event tries again
            }
            // Accepted sockets inherit O_NONBLOCK on Darwin; the connection blocks on its queues.
            let flags = fcntl(fd, F_GETFL)
            _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            let mac = FileDescriptorConnection(adopting: fd)
            beforeAdmit?()
            // One lock for the check, the number and the entry: a close either finds this
            // connection or this accept finds the relay closed.
            let admitted = state.withLock { s -> Bool in
                guard s.open, s.connections.count < limit else { return false }
                s.nextConnection += 1
                let id = s.nextConnection
                let task = Task {
                    await self.relay(id, mac: mac, guestPort: entry.guestPort, opener: opener)
                }
                s.connections[id] = Forwarded(sides: [mac], task: task)
                return true
            }
            if !admitted { mac.close() }  // over the limit or closing: closed at once
        }
    }

    private func relay(
        _ id: Int, mac: FileDescriptorConnection, guestPort: Int, opener: any PortForwardOpening
    ) async {
        defer { _ = state.withLock { $0.connections.removeValue(forKey: id) } }
        let guest: any GuestConnection
        do {
            guest = try await opener.openPortForward(guestPort: guestPort)
        } catch {
            mac.close()
            return
        }
        let kept = state.withLock { s -> Bool in
            guard s.connections[id] != nil else { return false }
            s.connections[id]?.sides.append(guest)
            return true
        }
        guard kept else {
            guest.close()
            mac.close()
            return
        }
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await Self.pump(from: mac, to: guest) }
            group.addTask { await Self.pump(from: guest, to: mac) }
            for await clean in group where !clean {
                mac.close()
                guest.close()
            }
        }
        mac.close()
        guest.close()
    }

    /// Copies `from` to `to` until `from` ends. A clean end half-closes `to`; returns false
    /// when an error ended it, or `to` cannot half-close.
    static func pump(from: any GuestConnection, to: any GuestConnection) async -> Bool {
        while true {
            let bytes: [UInt8]
            do { bytes = try await from.read(maxLength: chunk) } catch { return false }
            if bytes.isEmpty {
                guard let half = to as? any HalfClosableConnection else { return false }
                await half.closeWrite()
                return true
            }
            do { try await to.write(bytes) } catch { return false }
        }
    }

    // MARK: Binding

    enum BindResult {
        case bound(Int32)
        case inUse
        case failed(String)
    }

    /// Binds a non-blocking listener on the loopback address of `family` at `port`.
    ///
    /// No SO_REUSEADDR at first: with it, Darwin binds 127.0.0.1 beside another program's
    /// wildcard listener and the port would look free. On EADDRINUSE a connect to the loopback
    /// port tells the two causes apart: only a refusal shows that no program listens and that a
    /// closed connection's TIME_WAIT holds the port, so a bind with SO_REUSEADDR may take it.
    /// Every other result (an answer, a reset from a full accept queue, no answer in time, any
    /// other error) counts as a program on the port (`inUse`).
    static func bind(family: Int32, port: Int) -> BindResult {
        guard (1...65535).contains(port) else { return .failed("the port is out of range") }
        switch bindOnce(family: family, port: port, reuse: false) {
        case .failed(let code) where code == EADDRINUSE:
            // Review 3, B-L2, accepted: between this probe and the bind with SO_REUSEADDR below
            // another program can start a wildcard listener on the port. Darwin then binds the
            // loopback address beside it, the port looks free, and that program loses its
            // loopback traffic. The window is a few microseconds and no lock closes it.
            guard probeFindsNoListener(family: family, port: port) else { return .inUse }
            // The second bind of the window named above.
            switch bindOnce(family: family, port: port, reuse: true) {
            case .bound(let fd): return .bound(fd)
            case .failed(let code) where code == EADDRINUSE: return .inUse
            case .failed(let code): return .failed(String(cString: strerror(code)))
            }
        case .failed(let code): return .failed(String(cString: strerror(code)))
        case .bound(let fd): return .bound(fd)
        }
    }

    private enum Once {
        case bound(Int32)
        case failed(Int32)
    }

    private static func bindOnce(family: Int32, port: Int, reuse: Bool) -> Once {
        let fd = socket(family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return .failed(errno) }
        var on: Int32 = 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, size)
        if reuse { _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, size) }
        if family == AF_INET6 { _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &on, size) }
        let bound = withLoopback(family: family, port: port) { Darwin.bind(fd, $0, $1) }
        guard bound == 0, Darwin.listen(fd, backlog) == 0 else {
            let code = errno
            _ = Darwin.close(fd)
            return .failed(code)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        return .bound(fd)
    }

    /// True only when the connect error shows that nothing listens on the port.
    static func meansNoListener(_ code: Int32) -> Bool { code == ECONNREFUSED }

    /// True only when a connect to the loopback port is refused. The connect does not block:
    /// it waits at most `probeWait`, and no answer in that time is false. A connection is
    /// closed at once without a byte sent.
    static func probeFindsNoListener(family: Int32, port: Int) -> Bool {
        let fd = socket(family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        var on: Int32 = 1
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let connected = withLoopback(family: family, port: port) { Darwin.connect(fd, $0, $1) }
        if connected == 0 { return false }
        var code = errno
        if code == EINPROGRESS {
            var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var ready: Int32
            repeat { ready = poll(&poller, 1, probeWait) } while ready < 0 && errno == EINTR
            guard ready == 1 else { return false }
            var failure: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length) == 0 else {
                return false
            }
            code = failure
        }
        return meansNoListener(code)
    }

    private static func withLoopback(
        family: Int32, port: Int, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) -> Int32 {
        if family == AF_INET6 {
            var a = sockaddr_in6()
            a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_port = in_port_t(UInt16(port).bigEndian)
            a.sin6_addr = in6addr_loopback
            return withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    body($0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(UInt16(port).bigEndian)
        a.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        return withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    // MARK: For tests

    /// The addresses the listeners are bound to, as `address:port` read back from the sockets.
    public var boundAddresses: [String] {
        state.withLock { $0.listeners }.compactMap { $0.boundAddress() }
    }

    /// The forwarded connections open now, those being opened included.
    public var openConnections: Int { state.withLock { $0.connections.count } }

    /// The listener descriptors open now.
    public var listenerCount: Int { state.withLock { $0.listeners.count } }

    /// How many `close()` calls waited for one already under way.
    var closeJoins: Int { state.withLock { $0.closeJoins } }

    /// How many times the accept loop rested for want of descriptors.
    var acceptRests: Int { state.withLock { $0.acceptRests } }

    /// True from a `close()` until it has sent its states.
    var isClosing: Bool { state.withLock { $0.closing != nil } }
}

/// One listening socket and its read source. The source's cancel handler closes the descriptor.
final class ListenerSocket: @unchecked Sendable {
    let descriptor: Int32
    let family: Int32
    private let source = Mutex<(any DispatchSourceRead)?>(nil)

    init(descriptor: Int32, family: Int32) {
        self.descriptor = descriptor
        self.family = family
    }

    func attach(_ s: any DispatchSourceRead) {
        let fd = descriptor
        s.setCancelHandler { _ = Darwin.close(fd) }
        source.withLock { $0 = s }
    }

    /// Stops accepting for `delay`. A cancel meanwhile runs its handler after the resume.
    /// False when there is no source to rest.
    @discardableResult
    func rest(for delay: DispatchTimeInterval, on queue: DispatchQueue) -> Bool {
        guard let s = source.withLock({ $0 }) else { return false }
        s.suspend()
        queue.asyncAfter(deadline: .now() + delay) { s.resume() }
        return true
    }

    /// Cancels the source; `group` is left once the descriptor is closed.
    func cancel(in group: DispatchGroup) {
        group.enter()
        guard let s = source.withLock({ $0 }) else {
            _ = Darwin.close(descriptor)
            group.leave()
            return
        }
        let fd = descriptor
        s.setCancelHandler {
            _ = Darwin.close(fd)
            group.leave()
        }
        s.cancel()
    }

    func boundAddress() -> String? {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let ok = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        guard ok == 0 else { return nil }
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if storage.ss_family == sa_family_t(AF_INET6) {
            return withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in
                    var addr = p.pointee.sin6_addr
                    inet_ntop(AF_INET6, &addr, &text, socklen_t(text.count))
                    return "[\(String(cString: text))]:\(UInt16(bigEndian: p.pointee.sin6_port))"
                }
            }
        }
        return withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in
                var addr = p.pointee.sin_addr
                inet_ntop(AF_INET, &addr, &text, socklen_t(text.count))
                return "\(String(cString: text)):\(UInt16(bigEndian: p.pointee.sin_port))"
            }
        }
    }
}
