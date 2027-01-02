import AviaryKit
import AviaryTestSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import aviary

private func socketPair() -> (Int32, Int32) {
    var fds: [Int32] = [0, 0]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    return (fds[0], fds[1])
}

/// Reads up to `count` bytes on a thread of its own, waiting at most 60 s for each read; nil on
/// a timeout.
private func readBytes(_ descriptor: Int32, count: Int) async -> [UInt8]? {
    await onOwnThread { blockingRead(descriptor, count: count) }
}

private func blockingRead(_ descriptor: Int32, count: Int) -> [UInt8]? {
    var got: [UInt8] = []
    while got.count < count {
        var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&poller, 1, 60_000) > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: count - got.count)
        let n = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
        if n <= 0 { return got }
        got += buffer[0..<n]
    }
    return got
}

/// Writes all of `bytes`, waiting at most 60 s for room each time; false when not all went.
private func sendAll(_ descriptor: Int32, _ bytes: [UInt8]) -> Bool {
    bytes.withUnsafeBytes { raw in
        var sent = 0
        while sent < raw.count {
            var poller = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
            guard poll(&poller, 1, 60_000) > 0 else { return false }
            let n = Darwin.send(
                descriptor, raw.baseAddress! + sent, raw.count - sent, MSG_DONTWAIT)
            if n < 0 && errno == EAGAIN { continue }
            if n <= 0 { return false }
            sent += n
        }
        return true
    }
}

private func send(_ descriptor: Int32, _ text: String) {
    let bytes = Array(text.utf8)
    _ = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
}

/// `aviary ssh-proxy`.
@Suite(.serialized, .ownThreads) struct SSHProxyCommandTests {
    private let runId = "run_01ARZ3NDEKTSV4RRFFQ69G5FAV"

    /// One run of the command with socket pairs as standard input, standard output and the
    /// SSH gate. `person` writes the command's input; `guest` is the far end of the gate;
    /// `out` reads what the command printed.
    private final class Rig: Sendable {
        let world: RunWorld
        let person: Int32
        let guest: Int32
        let out: Int32
        let services: RunServices
        private let closing: [Int32]

        init(gate: Bool = true) throws {
            world = try RunWorld()
            let input = socketPair()
            let output = socketPair()
            let gatePair = socketPair()
            person = input.0
            out = output.0
            guest = gatePair.0
            if gate { world.daemon.sshFake { $0.gate = gatePair.1 } }
            var services = world.services()
            services.standard = StandardDescriptors(
                input: input.1, output: output.1, error: STDERR_FILENO)
            self.services = services
            closing = [input.0, input.1, output.0, output.1, gatePair.0, gatePair.1]
        }

        private let guestOpen = Mutex(true)

        /// The guest's sshd ends: its end of the gate is closed.
        func endGuest() {
            if guestOpen.withLock({
                let was = $0
                $0 = false
                return was
            }) {
                Darwin.close(guest)
            }
        }

        /// The command's status. After the limit the sockets are shut down and the test fails.
        func status(of task: Task<Int32, Never>) async -> Int32 {
            let expire: @Sendable () -> Void = { self.shutDown() }
            return await withLimit(expire) { await task.value }
        }

        /// Ends every wait on the sockets; the descriptors stay open for `close`.
        private func shutDown() {
            guestOpen.withLock { open in
                for descriptor in closing where open || descriptor != guest {
                    Darwin.shutdown(descriptor, SHUT_RDWR)
                }
            }
        }

        func close() {
            endGuest()
            for descriptor in closing where descriptor != guest { Darwin.close(descriptor) }
        }
    }

    private func command(_ arguments: [String]) throws -> SSHProxyCommand {
        try #require(try AviaryCommand.parseAsRoot(arguments) as? SSHProxyCommand)
    }

    @Test func bytesGoBothWaysAndTheGuestEndsTheCopy() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let proxy = try command(["ssh-proxy", runId])
        let task = Task { await proxy.perform(in: rig.world.context, services: rig.services) }
        send(rig.person, "SSH-2.0-client\r\n")
        #expect(await readBytes(rig.guest, count: 16) == Array("SSH-2.0-client\r\n".utf8))
        let binary: [UInt8] = [0, 1, 2, 0xFF, 0x1B, 0x0A, 0x00]
        _ = binary.withUnsafeBytes { write(rig.guest, $0.baseAddress, $0.count) }
        #expect(await readBytes(rig.out, count: binary.count) == binary)
        rig.endGuest()
        #expect(await rig.status(of: task) == 0)
        #expect(rig.world.stderr.isEmpty)
        #expect(rig.world.stdout.isEmpty)
        #expect(rig.world.daemon.sshFake { $0.opened } == [runId])
    }

    @Test func theEndOfInputIsAHalfCloseAndTheReplyStillArrives() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let proxy = try command(["ssh-proxy", runId])
        let task = Task { await proxy.perform(in: rig.world.context, services: rig.services) }
        send(rig.person, "bye")
        Darwin.shutdown(rig.person, SHUT_WR)
        // The guest sees the bytes and then the end of its input, and can still answer.
        #expect(await readBytes(rig.guest, count: 8) == Array("bye".utf8))
        send(rig.guest, "late reply")
        #expect(await readBytes(rig.out, count: 10) == Array("late reply".utf8))
        rig.endGuest()
        #expect(await rig.status(of: task) == 0)
    }

    /// A large stream in both directions at once does not stall on either side.
    @Test func aLargeStreamBothWaysCompletes() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let proxy = try command(["ssh-proxy", runId])
        let task = Task { await proxy.perform(in: rig.world.context, services: rig.services) }
        let size = 1_000_000
        let chunk = [UInt8](repeating: 0x41, count: size)
        // Each end on a thread of its own: no write or read may wait for a thread of the pool.
        async let fromPerson = onOwnThread { sendAll(rig.person, chunk) }
        async let fromGuest = onOwnThread { sendAll(rig.guest, chunk) }
        async let atGuest = readBytes(rig.guest, count: size)
        async let atOut = readBytes(rig.out, count: size)
        #expect(await atGuest?.count == size)
        #expect(await atOut?.count == size)
        #expect(await fromPerson)
        #expect(await fromGuest)
        rig.endGuest()
        #expect(await rig.status(of: task) == 0)
    }

    /// Security negative: standard output carries SSH only. A refused gate, an unreachable
    /// daemon and a bad id print nothing to it and one line to standard error.
    @Test func aRefusedGateGivesOneErrorLineAndNothingOnStandardOutput() async throws {
        let rig = try Rig(gate: false)
        defer { rig.close() }
        let status = await (try command(["ssh-proxy", runId])).perform(
            in: rig.world.context, services: rig.services)
        #expect(status == 69)
        let error = rig.world.stderr
        #expect(error.hasPrefix("aviary ssh-proxy: "))
        #expect(error.contains("no SSH gate in the fake"))
        #expect(error.filter { $0 == "\n" }.count == 1)
        #expect(rig.world.stdout.isEmpty)
        var poller = pollfd(fd: rig.out, events: Int16(POLLIN), revents: 0)
        #expect(poll(&poller, 1, 100) == 0)
    }

    @Test func anUnreachableDaemonGivesStatus69() async throws {
        let rig = try Rig()
        defer { rig.close() }
        var services = rig.services
        services.launcher = rig.world.launcher(reachable: false)
        let status = await (try command(["ssh-proxy", runId])).perform(
            in: rig.world.context, services: services)
        #expect(status == 69)
        #expect(rig.world.stderr.contains("not available"))
        #expect(rig.world.stdout.isEmpty)
    }

    @Test func aBadRunIdIsUsageAndNeverReachesTheDaemon() async throws {
        for bad in [
            "a b", "run;ls", "run\nHost x", "\u{1B}[31m", String(repeating: "a", count: 129),
        ] {
            let rig = try Rig()
            defer { rig.close() }
            let status = await (try command(["ssh-proxy", bad])).perform(
                in: rig.world.context, services: rig.services)
            #expect(status == 64)
            #expect(rig.world.daemon.sshFake { $0.opened }.isEmpty)
            #expect(rig.world.stdout.isEmpty)
        }
    }

    /// The word `desktop` opens the Desktop run's gate, not a run's.
    @Test func theWordDesktopOpensTheDesktopRun() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let proxy = try command(["ssh-proxy", "desktop"])
        let task = Task { await proxy.perform(in: rig.world.context, services: rig.services) }
        send(rig.person, "hi")
        #expect(await readBytes(rig.guest, count: 2) == Array("hi".utf8))
        rig.endGuest()
        #expect(await rig.status(of: task) == 0)
        #expect(rig.world.daemon.sshFake { $0.opened } == ["desktop"])
    }

    /// Security negative: a refused Desktop run gives one line on standard error and nothing on
    /// standard output, as a refused run does.
    @Test func aRefusedDesktopRunPrintsNothingOnStandardOutput() async throws {
        let rig = try Rig(gate: false)
        defer { rig.close() }
        let status = await (try command(["ssh-proxy", "desktop"])).perform(
            in: rig.world.context, services: rig.services)
        #expect(status == 69)
        #expect(rig.world.stderr.filter { $0 == "\n" }.count == 1)
        #expect(rig.world.stdout.isEmpty)
    }
}
