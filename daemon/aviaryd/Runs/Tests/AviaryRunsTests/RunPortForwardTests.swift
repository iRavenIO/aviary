import AviaryKit
import AviaryTelemetry
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// The forwarded ports over a run's life (ruling M1 of M5 wave 13): the listeners open when the
/// guest is ready, close at standby and every end, and open again at the wake. Ports are chosen
/// free at test time on loopback.
/// The guests' ends of the forwarded connections, per fake channels. Only this file forwards
/// ports, so only its runs reach this.
let forwardedGuests = Mutex<[ObjectIdentifier: [Int32]]>([:])

extension FakeChannels {
    /// A forwarded connection as a socket pair; the test plays the guest on the kept end.
    func openPortForward(guestPort: Int) async throws(AviaryError) -> any GuestConnection {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw AviaryError(.internal, message: "socketpair failed")
        }
        RunPortForwardTests.limitReads(pair[1])
        forwardedGuests.withLock { $0[ObjectIdentifier(self), default: []].append(pair[1]) }
        return FileDescriptorConnection(adopting: pair[0])
    }
}

/// Every blocking socket call runs on a Dispatch queue, never on the cooperative pool. A time
/// limit here only ends a test that hangs.
@Suite struct RunPortForwardTests {
    private static func blocking<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            DispatchQueue.global().async { continuation.resume(returning: body()) }
        }
    }

    /// A receive limit of 5 seconds that ends a hanging read.
    static func limitReads(_ fd: Int32) {
        var t = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// True when the stream really ended (EOF or a reset), false on the receive limit.
    private static func ends(_ fd: Int32) async -> Bool {
        await blocking {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, 4096) }
                if n > 0 { continue }
                if n < 0, errno == EINTR { continue }
                return n == 0 || errno == ECONNRESET
            }
        }
    }

    private func until(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<400 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    /// A loopback port free now.
    private static func freePort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        defer { Darwin.close(fd) }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in
                _ = Darwin.bind(fd, p, length)
                return getsockname(fd, p, &length)
            }
        }
        return Int(UInt16(bigEndian: a.sin_port))
    }

    /// True when something accepts a connection on 127.0.0.1:`port`. Off the pool.
    private static func listens(_ port: Int) async -> Bool {
        await blocking {
            guard let fd = client(port) else { return false }
            Darwin.close(fd)
            return true
        }
    }

    /// A client connected to 127.0.0.1:`port`, or nil. Blocks: call it through `blocking`.
    private static func client(_ port: Int) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        limitReads(fd)
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(UInt16(port).bigEndian)
        a.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        let ok = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard ok == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private func world(port: Int, protocolNumber: Int) -> (World, StandbyTestClock) {
        let time = StandbyTestClock()
        let w = World(standbyClock: time)
        w.config.set(
            FrozenRunConfig(
                configHash: "hash-1", ports: [PortForwardEntry(macPort: port, guestPort: 8080)]))
        w.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = protocolNumber } }
        }
        return (w, time)
    }

    private func forwardPorts(_ w: World) -> [[Int]] {
        (w.vms.firstChannels?.sent ?? []).compactMap {
            if case .configureRun(let run) = $0 { return run.forwardPorts }
            return nil
        }
    }

    @Test func listenersFollowStandbyWakeAndEnd() async throws {
        let port = Self.freePort()
        let (w, time) = world(port: port, protocolNumber: GuestProtocol.current)
        let started = try await w.startRunning()
        let id = started.runId
        #expect(forwardPorts(w) == [[8080]])
        #expect(await Self.listens(port))
        #expect(
            await w.coordinator.portRelay(id)?.boundAddresses.contains("127.0.0.1:\(port)") == true)

        // Standby closes the listener.
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(60))
        #expect(await until { await w.coordinator.isStandby(id) })
        #expect(!(await Self.listens(port)))

        // The wake opens it again.
        _ = try await w.coordinator.attach(id)
        #expect(await Self.listens(port))

        // The end closes it for good: no listener, no relay left.
        w.agentExits()
        _ = await w.coordinator.end(of: id)
        #expect(!(await Self.listens(port)))
        #expect(await w.coordinator.portRelay(id) == nil)
        #expect(
            await until {
                w.records.portStates.withLock { $0.map(\.state) }
                    == [.listening, .closed, .listening, .closed]
            })
        #expect(w.records.portStates.withLock { $0 }.allSatisfy { $0.runId == id.rawValue })
    }

    /// Ruling M1, review L-7: standby ends the forwarded connections that are open, on both
    /// sides, not only the listener.
    @Test func standbyEndsLiveForwardedConnections() async throws {
        let port = Self.freePort()
        let (w, time) = world(port: port, protocolNumber: GuestProtocol.current)
        let started = try await w.startRunning()
        let id = started.runId
        let channels = try #require(w.vms.firstChannels)
        let key = ObjectIdentifier(channels)
        defer {
            let fds = forwardedGuests.withLock { $0.removeValue(forKey: key) ?? [] }
            for fd in fds { Darwin.close(fd) }
        }
        let client = try #require(await Self.blocking { Self.client(port) })
        defer { Darwin.close(client) }
        #expect(await until { forwardedGuests.withLock { $0[key]?.count == 1 } })
        let guest = try #require(forwardedGuests.withLock { $0[key]?.first })
        #expect(await until { await w.coordinator.portRelay(id)?.openConnections == 1 })

        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(60))
        #expect(await until { await w.coordinator.isStandby(id) })
        #expect(await Self.ends(client))
        #expect(await Self.ends(guest))
        #expect(await until { await w.coordinator.portRelay(id)?.openConnections == 0 })

        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    /// An image older than protocol 5: the run still starts, the guest gets no `forwardPorts`,
    /// nothing listens, and the port is reported `failed` with the reason.
    @Test func anOlderGuestStartsWithoutForwarding() async throws {
        let port = Self.freePort()
        let (w, _) = world(port: port, protocolNumber: GuestProtocol.firstPortForwardProtocol - 1)
        let started = try await w.startRunning()
        #expect(w.records.run(started.runId)?.state == .running)
        #expect(forwardPorts(w) == [[]])
        #expect(!(await Self.listens(port)))
        #expect(await until { w.records.portStates.withLock { $0.count } == 1 })
        let state = try #require(w.records.portStates.withLock { $0.first })
        #expect(state.state == .failed)
        #expect(state.reason == GuestProtocol.noPortForwardMessage)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        #expect(await w.coordinator.portRelay(started.runId) == nil)
    }

    /// A run without forwarded ports opens no relay and sends no port state.
    @Test func noPortsNoRelay() async throws {
        let w = World()
        let started = try await w.startRunning()
        #expect(await w.coordinator.portRelay(started.runId) == nil)
        #expect(forwardPorts(w) == [[]])
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        #expect(w.records.portStates.withLock { $0 }.isEmpty)
    }
}
