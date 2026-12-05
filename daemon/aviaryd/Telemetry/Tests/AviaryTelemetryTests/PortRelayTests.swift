import AviaryKit
import Darwin
import Dispatch
import Synchronization
import Testing

@testable import AviaryTelemetry

/// The Mac side of port forwarding (ruling M1 of M5 wave 13). Every port is chosen free at test
/// time on loopback; nothing leaves the Mac.
///
/// Every blocking socket call of a test runs on a Dispatch queue (`blocking`), never on the
/// cooperative pool, so it cannot starve the tests beside it. A time limit here only ends a
/// test that hangs; no result rests on one.
@Suite struct PortRelayTests {
    static let runId = "r_01JAAAAAAAAAAAAAAAAAAAAAAA"

    /// Runs `body` on a Dispatch queue and waits for it without holding a cooperative thread.
    static func blocking<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            DispatchQueue.global().async { continuation.resume(returning: body()) }
        }
    }

    /// Polls `condition` every 10 ms, at most 500 times; the bound only ends a hanging test.
    static func until(_ condition: @Sendable () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// A socket pair per forwarded connection; the test plays the guest on the kept end.
    final class PairOpener: PortForwardOpening {
        let guests = Mutex<[Int32]>([])
        let asked = Mutex<[Int]>([])

        func openPortForward(guestPort: Int) async throws(AviaryError) -> any GuestConnection {
            asked.withLock { $0.append(guestPort) }
            var pair: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
                throw AviaryError(.internal, message: "socketpair failed")
            }
            PortRelayTests.timeouts(pair[1])
            guests.withLock { $0.append(pair[1]) }
            return FileDescriptorConnection(adopting: pair[0])
        }

        func nextGuest(after count: Int) async throws -> Int32 {
            let found = await PortRelayTests.until { self.guests.withLock { $0.count > count } }
            guard found else {
                throw AviaryError(.internal, message: "no forwarded connection reached the guest")
            }
            return guests.withLock { $0[count] }
        }

        deinit { for fd in guests.withLock({ $0 }) { Darwin.close(fd) } }
    }

    /// An open that never gets the guest's answer: it waits until its task is cancelled.
    final class StalledOpener: PortForwardOpening {
        let started = Mutex(0)
        let cancelled = Mutex(0)

        func openPortForward(guestPort: Int) async throws(AviaryError) -> any GuestConnection {
            started.withLock { $0 += 1 }
            try? await Task.sleep(for: .seconds(3600))
            if Task.isCancelled { cancelled.withLock { $0 += 1 } }
            throw AviaryError(.invalidState, message: "no answer")
        }
    }

    final class States: Sendable {
        let all = Mutex<[PortForwardState]>([])
        var emit: @Sendable (PortForwardState) -> Void {
            { s in self.all.withLock { $0.append(s) } }
        }
        var kinds: [PortForwardState.State] { all.withLock { $0.map(\.state) } }
    }

    /// A receive limit that ends a hanging read, and no SIGPIPE.
    static func timeouts(_ fd: Int32) {
        var t = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// A TCP socket bound to `address`:`port` (port 0 picks one), listening. Returns the
    /// descriptor and the port.
    static func listener(
        _ address: in_addr_t = INADDR_LOOPBACK, port: Int = 0, backlog: Int32 = 4
    ) throws -> (Int32, Int) {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(UInt16(port).bigEndian)
        a.sin_addr = in_addr(s_addr: address.bigEndian)
        let ok = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard ok == 0, Darwin.listen(fd, backlog) == 0 else {
            Darwin.close(fd)
            throw AviaryError(.internal, message: "bind failed: \(errno)")
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return (fd, Int(UInt16(bigEndian: a.sin_port)))
    }

    /// A Mac port free now.
    static func freePort() throws -> Int {
        let (fd, port) = try listener()
        Darwin.close(fd)
        return port
    }

    /// A connect to the loopback `port` (`::1` when `v6`): the descriptor, or nil and the
    /// error. The connect waits at most 5 seconds, which only ends a hang.
    static func connect(_ port: Int, v6: Bool = false) -> (Int32?, Int32) {
        let fd = socket(v6 ? AF_INET6 : AF_INET, SOCK_STREAM, IPPROTO_TCP)
        timeouts(fd)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var result: Int32
        if v6 {
            var a = sockaddr_in6()
            a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_port = in_port_t(UInt16(port).bigEndian)
            a.sin6_addr = in6addr_loopback
            result = withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        } else {
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = in_port_t(UInt16(port).bigEndian)
            a.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
            result = withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        var code: Int32 = result == 0 ? 0 : errno
        if result != 0, code == EINPROGRESS {
            var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            if poll(&p, 1, 5000) == 1 {
                var failure: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length)
                code = failure
            } else {
                code = ETIMEDOUT
            }
        }
        guard code == 0 else {
            Darwin.close(fd)
            return (nil, code)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        return (fd, 0)
    }

    /// A client connected to the loopback `port`, or nil when refused. Off the pool.
    static func connectClient(_ port: Int, v6: Bool = false) async -> Int32? {
        await blocking { connect(port, v6: v6).0 }
    }

    static func write(_ fd: Int32, _ text: String) {
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, bytes.count) }
    }

    /// What one side read up to the end of the stream. `ended` is true only when the stream
    /// really ended (EOF or a reset); the receive limit gives false.
    struct Read: Equatable, Sendable {
        var text: String
        var ended: Bool
    }

    /// Everything up to the end of the stream. Off the pool.
    static func readAll(_ fd: Int32) async -> Read {
        await blocking {
            var out: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, 4096) }
                if n > 0 {
                    out += buffer.prefix(n)
                    continue
                }
                if n < 0, errno == EINTR { continue }
                let ended = n == 0 || errno == ECONNRESET
                return Read(text: String(decoding: out, as: UTF8.self), ended: ended)
            }
        }
    }

    func relay(
        _ entries: [PortForwardEntry], opener: (any PortForwardOpening)? = PairOpener(),
        protocolNumber: Int? = GuestProtocol.current, limit: Int = PortRelay.connectionLimit,
        states: States
    ) -> PortRelay {
        PortRelay(
            runId: Self.runId, entries: entries, guestProtocol: protocolNumber, opener: opener,
            connectionLimit: limit, emit: states.emit)
    }

    /// Security: the listeners are bound to 127.0.0.1 and ::1 only, read back from the sockets,
    /// never to the wildcard address.
    @Test func listensOnLoopbackOnly() async throws {
        let port = try Self.freePort()
        let states = States()
        let r = relay([PortForwardEntry(macPort: port, guestPort: 8080)], states: states)
        await r.open()
        let bound = Set(r.boundAddresses)
        #expect(bound.contains("127.0.0.1:\(port)"))
        #expect(bound.isSubset(of: ["127.0.0.1:\(port)", "[::1]:\(port)"]))
        #expect(!bound.contains { $0.hasPrefix("0.0.0.0") || $0.hasPrefix("[::]") })
        #expect(states.kinds == [.listening])
        await r.close()
    }

    /// A program on the port: no listener, `inUse`, and opening the others goes on. A wildcard
    /// listener counts too (with SO_REUSEADDR Darwin would bind 127.0.0.1 beside it).
    @Test func aPortInUseIsReportedAndSkipped() async throws {
        let (loopback, taken) = try Self.listener()
        defer { Darwin.close(loopback) }
        let (wildcard, takenWide) = try Self.listener(INADDR_ANY)
        defer { Darwin.close(wildcard) }
        let free = try Self.freePort()
        let states = States()
        let r = relay(
            [
                PortForwardEntry(macPort: taken, guestPort: 1),
                PortForwardEntry(macPort: takenWide, guestPort: 2),
                PortForwardEntry(macPort: free, guestPort: 3),
            ], states: states)
        await r.open()
        #expect(states.kinds == [.inUse, .inUse, .listening])
        #expect(r.boundAddresses.allSatisfy { $0.hasSuffix(":\(free)") })
        await r.close()
        // Only the port that listened is closed.
        #expect(states.kinds == [.inUse, .inUse, .listening, .closed])
    }

    /// Review M-1: only a refused connect means no program listens. A reset, no answer in
    /// time, or any other error counts as in use.
    @Test func onlyARefusalMeansThePortIsFree() {
        #expect(PortRelay.meansNoListener(ECONNREFUSED))
        for code in [ECONNRESET, ETIMEDOUT, EINTR, EAGAIN, ENETUNREACH, EHOSTUNREACH, 0] {
            #expect(!PortRelay.meansNoListener(code), "errno \(code)")
        }
    }

    /// Security, review M-1: a program listening on the wildcard address whose accept queue is
    /// full answers a connect with a reset. The port is still in use: the relay must not bind
    /// 127.0.0.1 beside it with SO_REUSEADDR and take its loopback clients.
    @Test func aWildcardListenerWithAFullQueueIsInUse() async throws {
        let (wildcard, port) = try Self.listener(INADDR_ANY, backlog: 1)
        defer { Darwin.close(wildcard) }
        // Fill the queue: nothing accepts, so connects succeed until the kernel resets one.
        let (queued, reset) = await Self.blocking { () -> ([Int32], Int32) in
            var queued: [Int32] = []
            for _ in 0..<256 {
                let (fd, code) = Self.connect(port)
                guard let fd else { return (queued, code) }
                queued.append(fd)
            }
            return (queued, 0)
        }
        defer { for fd in queued { Darwin.close(fd) } }
        // The case of the review: the next connect gets a reset, not a refusal.
        try #require(reset == ECONNRESET, "the full queue answered errno \(reset)")
        let states = States()
        let r = relay([PortForwardEntry(macPort: port, guestPort: 80)], states: states)
        await r.open()
        #expect(states.kinds == [.inUse])
        #expect(r.listenerCount == 0)
        await r.close()
    }

    /// The relay carries bytes both ways, and the end of one side's input reaches the other
    /// as EOF while the answer still comes back (half-close).
    @Test func relaysWithHalfClose() async throws {
        let port = try Self.freePort()
        let opener = PairOpener()
        let states = States()
        let r = relay(
            [PortForwardEntry(macPort: port, guestPort: 3000)], opener: opener, states: states)
        await r.open()
        let client = try #require(await Self.connectClient(port))
        defer { Darwin.close(client) }
        Self.write(client, "request")
        _ = shutdown(client, SHUT_WR)
        let guest = try await opener.nextGuest(after: 0)
        #expect(await Self.readAll(guest) == Read(text: "request", ended: true))
        Self.write(guest, "answer after EOF")
        _ = shutdown(guest, SHUT_WR)
        #expect(await Self.readAll(client) == Read(text: "answer after EOF", ended: true))
        #expect(opener.asked.withLock { $0 } == [3000])
        await r.close()
    }

    /// The ::1 listener accepts and relays too, when the Mac has an IPv6 loopback.
    @Test func theIPv6ListenerRelays() async throws {
        let port = try Self.freePort()
        let opener = PairOpener()
        let states = States()
        let r = relay(
            [PortForwardEntry(macPort: port, guestPort: 3000)], opener: opener, states: states)
        await r.open()
        guard r.boundAddresses.contains("[::1]:\(port)") else {
            // No ::1 here: the state says so.
            #expect(states.all.withLock { $0.first?.reason.contains("127.0.0.1 only") } == true)
            await r.close()
            return
        }
        let client = try #require(await Self.connectClient(port, v6: true))
        defer { Darwin.close(client) }
        Self.write(client, "over ::1")
        _ = shutdown(client, SHUT_WR)
        let guest = try await opener.nextGuest(after: 0)
        #expect(await Self.readAll(guest) == Read(text: "over ::1", ended: true))
        await r.close()
    }

    /// Security: at most `limit` forwarded connections at once; one more is closed at once and
    /// never reaches the guest.
    @Test func theConnectionLimitHolds() async throws {
        let port = try Self.freePort()
        let opener = PairOpener()
        let states = States()
        let limit = PortRelay.connectionLimit
        let r = relay(
            [PortForwardEntry(macPort: port, guestPort: 80)], opener: opener, states: states)
        await r.open()
        var clients: [Int32] = []
        defer { for c in clients { Darwin.close(c) } }
        for _ in 0..<limit { clients.append(try #require(await Self.connectClient(port))) }
        _ = try await opener.nextGuest(after: limit - 1)
        #expect(r.openConnections == limit)
        let extra = try #require(await Self.connectClient(port))
        defer { Darwin.close(extra) }
        // Closed by the relay: the stream really ended, the receive limit did not stop it.
        #expect(await Self.readAll(extra) == Read(text: "", ended: true))
        #expect(opener.guests.withLock { $0.count } == limit)
        #expect(r.openConnections == limit)
        await r.close()
        #expect(r.openConnections == 0)
    }

    /// Close (standby, stop, end) leaves no listener and no connection; open (resume) listens
    /// again on the same port.
    @Test func closeLeavesNothingAndOpenListensAgain() async throws {
        let port = try Self.freePort()
        let opener = PairOpener()
        let states = States()
        let r = relay(
            [PortForwardEntry(macPort: port, guestPort: 80)], opener: opener, states: states)
        await r.open()
        let client = try #require(await Self.connectClient(port))
        defer { Darwin.close(client) }
        let guest = try await opener.nextGuest(after: 0)
        await r.close()
        #expect(r.listenerCount == 0)
        #expect(r.openConnections == 0)
        #expect(await Self.connectClient(port) == nil)
        // The forwarded connection was ended on both sides.
        #expect(await Self.readAll(client) == Read(text: "", ended: true))
        #expect(await Self.readAll(guest) == Read(text: "", ended: true))
        await r.open()
        #expect(states.kinds == [.listening, .closed, .listening])
        let again = try #require(await Self.connectClient(port))
        Darwin.close(again)
        await r.close()
        #expect(await Self.connectClient(port) == nil)
        #expect(states.kinds == [.listening, .closed, .listening, .closed])
    }

    /// Review L-1: a close that runs while a connection is being accepted either ends that
    /// connection or never sees it admitted. Here the close comes between the accept and the
    /// admission: nothing is admitted, the guest is never asked, the client sees the end.
    @Test func aCloseDuringAnAcceptKeepsNothing() async throws {
        let port = try Self.freePort()
        let opener = PairOpener()
        let states = States()
        final class Hold: Sendable {
            let relay = Mutex<PortRelay?>(nil)
            let close = Mutex<Task<Void, Never>?>(nil)
            let fired = Mutex(false)
        }
        let hold = Hold()
        let r = PortRelay(
            runId: Self.runId, entries: [PortForwardEntry(macPort: port, guestPort: 80)],
            guestProtocol: GuestProtocol.current, opener: opener,
            connectionLimit: PortRelay.connectionLimit, accept: PortRelay.systemAccept,
            beforeAdmit: {
                let first = hold.fired.withLock { fired in
                    defer { fired = true }
                    return !fired
                }
                guard first, let relay = hold.relay.withLock({ $0 })
                else { return }
                hold.close.withLock { $0 = Task { await relay.close() } }
                // On the accept queue, not the pool: wait until the close has taken the state.
                for _ in 0..<5000 where !relay.isClosing { usleep(1000) }
            }, emit: states.emit)
        hold.relay.withLock { $0 = r }
        await r.open()
        let client = try #require(await Self.connectClient(port))
        defer { Darwin.close(client) }
        let closing = await Self.until { hold.close.withLock { $0 } != nil }
        try #require(closing)
        await hold.close.withLock { $0 }?.value
        #expect(await Self.readAll(client) == Read(text: "", ended: true))
        #expect(r.openConnections == 0)
        #expect(opener.asked.withLock { $0 }.isEmpty)
        #expect(states.kinds == [.listening, .closed])
    }

    /// Review 3, B-M1: a final close that comes before `open()` takes its lock (the run ended
    /// while the coordinator's actor was free) is never undone: nothing listens after it.
    @Test func aFinalCloseBeforeOpenKeepsTheRelayClosed() async throws {
        let port = try Self.freePort()
        let states = States()
        let hold = Mutex<PortRelay?>(nil)
        let r = PortRelay(
            runId: Self.runId, entries: [PortForwardEntry(macPort: port, guestPort: 80)],
            guestProtocol: GuestProtocol.current, opener: PairOpener(),
            connectionLimit: PortRelay.connectionLimit, accept: PortRelay.systemAccept,
            beforeAdmit: nil,
            beforeOpen: {
                guard let relay = hold.withLock({ $0 }) else { return }
                await relay.close(final: true)
            }, emit: states.emit)
        hold.withLock { $0 = r }
        await r.open()
        hold.withLock { $0 = nil }
        #expect(r.boundAddresses.isEmpty)
        let client = await Self.connectClient(port)
        if let client { Darwin.close(client) }
        #expect(client == nil)
        #expect(states.kinds.isEmpty)
        // A later open (a wake after the end) binds nothing either.
        await r.open()
        #expect(r.boundAddresses.isEmpty)
        #expect(states.kinds.isEmpty)
    }

    /// Review 3, B-L1: a close while the binds run stops them. An entry after the close sends
    /// no state, not even `inUse`, so nothing follows the close's `closed`.
    @Test func aCloseDuringTheBindsStopsThem() async throws {
        let (taken, takenPort) = try Self.listener()
        defer { Darwin.close(taken) }
        let free = try Self.freePort()
        let states = States()
        let hold = Mutex<PortRelay?>(nil)
        let r = PortRelay(
            runId: Self.runId,
            entries: [
                PortForwardEntry(macPort: free, guestPort: 1),
                PortForwardEntry(macPort: takenPort, guestPort: 2),
            ],
            guestProtocol: GuestProtocol.current, opener: PairOpener(),
            connectionLimit: PortRelay.connectionLimit, accept: PortRelay.systemAccept,
            beforeAdmit: nil,
            beforeBind: { entry in
                guard entry.macPort == takenPort, let relay = hold.withLock({ $0 }) else { return }
                // On the bind queue, which the close does not use: wait until it is done.
                let done = DispatchSemaphore(value: 0)
                Task {
                    await relay.close()
                    done.signal()
                }
                done.wait()
            }, emit: states.emit)
        hold.withLock { $0 = r }
        await r.open()
        hold.withLock { $0 = nil }
        #expect(states.kinds == [.listening, .closed])
        #expect(r.boundAddresses.isEmpty)
    }

    /// Review L-3: `close()` ends an open still waiting for the guest's answer.
    @Test func closeEndsAnOpenWaitingForTheGuest() async throws {
        let port = try Self.freePort()
        let opener = StalledOpener()
        let states = States()
        let r = relay(
            [PortForwardEntry(macPort: port, guestPort: 80)], opener: opener, states: states)
        await r.open()
        let client = try #require(await Self.connectClient(port))
        defer { Darwin.close(client) }
        #expect(await Self.until { opener.started.withLock { $0 } == 1 })
        await r.close()
        #expect(await Self.until { opener.cancelled.withLock { $0 } == 1 })
        #expect(await Self.until { r.openConnections == 0 })
        #expect(await Self.readAll(client) == Read(text: "", ended: true))
    }

    /// Review L-4: a second `close()` while one is under way returns only after the `closed`
    /// states went out, so whoever ends the state stream after it loses none.
    @Test func aSecondCloseWaitsForTheFirst() async throws {
        let port = try Self.freePort()
        let states = States()
        let r = relay([PortForwardEntry(macPort: port, guestPort: 80)], states: states)
        await r.open()
        // Hold the accept queue, where the listeners' cancel handlers run, so the first close
        // stays under way.
        let gate = DispatchSemaphore(value: 0)
        r.queue.async { gate.wait() }
        let first = Task { await r.close() }
        #expect(await Self.until { r.isClosing })
        let second = Task { () async -> [PortForwardState.State] in
            await r.close()
            return states.kinds
        }
        let done = Mutex(false)
        let watcher = Task {
            _ = await second.value
            done.withLock { $0 = true }
        }
        #expect(await Self.until { done.withLock { $0 } || r.closeJoins == 1 })
        gate.signal()
        #expect(await second.value == [.listening, .closed])
        await first.value
        await watcher.value
        #expect(states.kinds == [.listening, .closed])
    }

    /// Review L-6: out of descriptors, the accept loop rests instead of spinning, and accepts
    /// again after the rest.
    @Test func theAcceptLoopRestsWhenOutOfDescriptors() async throws {
        let port = try Self.freePort()
        let opener = PairOpener()
        let states = States()
        let failures = Mutex(3)
        let r = PortRelay(
            runId: Self.runId, entries: [PortForwardEntry(macPort: port, guestPort: 80)],
            guestProtocol: GuestProtocol.current, opener: opener,
            connectionLimit: PortRelay.connectionLimit,
            accept: { listener in
                let fail = failures.withLock { n in
                    defer { n = max(n - 1, 0) }
                    return n > 0
                }
                return fail ? (-1, EMFILE) : PortRelay.systemAccept(listener)
            }, beforeAdmit: nil, emit: states.emit)
        await r.open()
        let client = try #require(await Self.connectClient(port))
        defer { Darwin.close(client) }
        _ = try await opener.nextGuest(after: 0)
        #expect(r.acceptRests == 3)
        await r.close()
    }

    /// An image older than protocol 5, or no channels: every port `failed`, nothing listens.
    @Test func anOlderGuestForwardsNothing() async throws {
        let port = try Self.freePort()
        for (proto, opener) in [
            (GuestProtocol.firstPortForwardProtocol - 1, PairOpener() as (any PortForwardOpening)?),
            (GuestProtocol.current, nil), (nil, PairOpener()),
        ] as [(Int?, (any PortForwardOpening)?)] {
            let states = States()
            let r = relay(
                [PortForwardEntry(macPort: port, guestPort: 80)], opener: opener,
                protocolNumber: proto, states: states)
            await r.open()
            let got = states.all.withLock { $0 }
            #expect(got.map(\.state) == [.failed])
            #expect(got.first?.reason == GuestProtocol.noPortForwardMessage)
            #expect(r.listenerCount == 0)
            #expect(await Self.connectClient(port) == nil)
            await r.close()
            #expect(states.kinds == [.failed])
        }
    }

    // MARK: GuestChannels.openPortForward

    private func helloChannels(
        _ connector: TestConnector, protocolNumber: Int,
        clock: any TelemetryClock = SuspendingTelemetryClock()
    ) async throws -> (GuestChannels, GuestEnd) {
        let channels = GuestChannels(
            connector: connector,
            settings: Fixture.fastSettings(
                protocolCurrent: min(GuestProtocol.current, protocolNumber + 1)),
            clock: clock, handlers: Recorder().handlers, kind: .run)
        await channels.start()
        let control = try #require(await connector.nextGuest(.control))
        try control.send(.hello(Fixture.hello(protocolNumber: protocolNumber)))
        _ = try await channels.waitForHello()
        return (channels, control)
    }

    /// Reads the 9-byte open frame on the guest's end. Off the pool.
    private static func readOpen(_ guest: GuestEnd) async -> [UInt8] {
        await blocking {
            var open = [UInt8](repeating: 0, count: 9)
            let n = open.withUnsafeMutableBytes { Darwin.read(guest.descriptor, $0.baseAddress, 9) }
            return n == 9 ? open : []
        }
    }

    /// Negative: a guest of protocol 4 gets the exact message and port 1018 is never touched.
    @Test func aProtocolFourGuestIsNeverConnected() async throws {
        let connector = TestConnector(listening: [.control, .events, .forward])
        let (channels, control) = try await helloChannels(connector, protocolNumber: 4)
        await #expect(
            throws: AviaryError(.invalidState, message: GuestProtocol.noPortForwardMessage)
        ) {
            _ = try await channels.openPortForward(guestPort: 8080)
        }
        #expect(connector.attempts(.forward) == 0)
        await channels.close()
        _ = control
    }

    /// The open frame goes out; ready hands the connection over, a refusal throws and closes.
    @Test func openSendsTheFrameAndReadsTheAnswer() async throws {
        let connector = TestConnector(listening: [.control, .events, .forward])
        let (channels, control) = try await helloChannels(
            connector, protocolNumber: GuestProtocol.current)
        async let opened = channels.openPortForward(guestPort: 8080)
        let guest = try #require(await connector.nextGuest(.forward))
        Self.timeouts(guest.descriptor)
        #expect(try PortForwardFrame.decodeOpen(await Self.readOpen(guest)) == 8080)
        guest.send(bytes: PortForwardFrame.ready + Array("raw".utf8))
        let connection = try await opened
        // The bytes after the answer belong to the relay: none was taken by the open.
        #expect(try await connection.read(maxLength: 16) == Array("raw".utf8))
        connection.close()

        let refused = Task { () async -> Bool in
            (try? await channels.openPortForward(guestPort: 9090)) == nil
        }
        let second = try #require(await connector.nextGuest(.forward))
        Self.timeouts(second.descriptor)
        _ = await Self.readOpen(second)
        second.send(
            bytes: PortForwardFrame.refusedFrame(PortForwardFrame.Refusal.notForwarded.rawValue))
        #expect(await refused.value)
        #expect(await Self.readAll(second.descriptor) == Read(text: "", ended: true))
        await channels.close()
        _ = control
    }

    /// Review L-3: a guest that takes the open frame and never answers holds nothing past the
    /// answer limit: the open throws and the connection is closed. The clock is moved by hand.
    @Test func aGuestThatNeverAnswersIsCutOff() async throws {
        let connector = TestConnector(listening: [.control, .events, .forward])
        let clock = ManualClock()
        let (channels, control) = try await helloChannels(
            connector, protocolNumber: GuestProtocol.current, clock: clock)
        let wait = GuestChannelSettings().forwardAnswerWait
        let opened = Task { () async -> AviaryError? in
            do throws(AviaryError) {
                _ = try await channels.openPortForward(guestPort: 8080)
                return nil
            } catch {
                return error
            }
        }
        let guest = try #require(await connector.nextGuest(.forward))
        Self.timeouts(guest.descriptor)
        #expect(try PortForwardFrame.decodeOpen(await Self.readOpen(guest)) == 8080)
        // The guest stays silent. Move the clock past the limit until the open gives up.
        let outcome = Mutex<AviaryError?>(nil)
        let finished = Mutex(false)
        let watcher = Task {
            let error = await opened.value
            outcome.withLock { $0 = error }
            finished.withLock { $0 = true }
        }
        for _ in 0..<500 where !finished.withLock({ $0 }) {
            clock.advance(by: wait)
            try? await Task.sleep(for: .milliseconds(10))
        }
        try #require(finished.withLock { $0 }, "the open still waits for the guest")
        await watcher.value
        #expect(
            outcome.withLock { $0 }?.message
                == "The guest did not answer the forwarded connection in time.")
        #expect(await Self.readAll(guest.descriptor) == Read(text: "", ended: true))
        await channels.close()
        _ = control
    }
}
