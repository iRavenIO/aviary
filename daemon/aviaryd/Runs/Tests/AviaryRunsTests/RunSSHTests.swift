import AviaryKit
import AviaryTelemetry
import AviaryTestSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// The SSH gate on the coordinator: the key goes to a guest of protocol
/// 12 or later only, a connection opens in a Running run that has the gate only, at most four a
/// run, and an open connection keeps the run from standby.
@Suite(.serialized, .ownThreads) struct RunSSHTests {
    static let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest aviary"

    static func world(
        protocolNumber: Int = GuestProtocol.firstSSHProtocol, clock: StandbyTestClock? = nil,
        key: @escaping @Sendable () throws(AviaryError) -> String = { RunSSHTests.key }
    ) -> World {
        let w = World(standbyClock: clock, sshPublicKey: key)
        w.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = protocolNumber } }
        }
        return w
    }

    static func configure(_ w: World) -> ConfigureRun? {
        for message in w.vms.firstChannels?.sent ?? [] {
            if case .configureRun(let configure) = message { return configure }
        }
        return nil
    }

    private func until(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<400 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    /// The code `openSSH` refuses with; nil when it opened (the connection is closed again).
    private func refused(_ w: World, _ id: RunID) async -> AviaryError.Code? {
        do {
            try await w.coordinator.openSSH(id).close()
            return nil
        } catch {
            return error.code
        }
    }

    private func closeGuests(_ w: World) {
        for guest in w.vms.firstChannels?.sshGuests.withLock({ $0 }) ?? [] { Darwin.close(guest) }
    }

    // MARK: The key in configureRun

    @Test func aGuestWithTheGateGetsTheKey() async throws {
        let w = Self.world()
        _ = try await w.startRunning(ssh: true)
        #expect(Self.configure(w)?.ssh == ConfigureRunSSH(authorizedKey: Self.key))
    }

    /// Negative: a run that did not ask for the gate sends no key.
    @Test func aRunThatDidNotAskSendsNoKey() async throws {
        let w = Self.world()
        _ = try await w.startRunning()
        #expect(try #require(Self.configure(w)).ssh == nil)
    }

    /// Negative: a guest older than protocol 12 gets no key, the run still starts, and one line
    /// says why.
    @Test func anOlderGuestGetsNoKeyAndOneLine() async throws {
        let w = Self.world(protocolNumber: GuestProtocol.firstSSHProtocol - 1)
        let started = try await w.startRunning(ssh: true)
        #expect(try #require(Self.configure(w)).ssh == nil)
        #expect(w.daemonLogLines.filter { $0.contains(GuestProtocol.noSSHMessage) }.count == 1)
        #expect(await refused(w, started.runId) == .invalidState)
    }

    /// Negative: a key that cannot be made starts the run without the gate.
    @Test func aKeyThatFailsStartsTheRunWithoutTheGate() async throws {
        let w = Self.world(key: { () throws(AviaryError) -> String in
            throw AviaryError(.internal, message: "no key")
        })
        let started = try await w.startRunning(ssh: true)
        #expect(try #require(Self.configure(w)).ssh == nil)
        #expect(await refused(w, started.runId) == .invalidState)
    }

    // MARK: Opening

    /// Negative: a run that has no gate is refused, and no connection is made.
    @Test func aRunWithoutTheGateIsRefused() async throws {
        let w = Self.world()
        let started = try await w.startRunning()
        #expect(await refused(w, started.runId) == .invalidState)
        #expect(!w.log.has("channels.openSSH"))
    }

    /// Negative: a stopped run is refused.
    @Test func aStoppedRunIsRefused() async throws {
        let w = Self.world()
        let started = try await w.startRunning(ssh: true)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        #expect(await refused(w, started.runId) == .invalidState)
        #expect(!w.log.has("channels.openSSH"))
    }

    /// A half-close passes through the slot wrapper to the guest and keeps the slot; the guest's
    /// answer still arrives; the guest's end then reads as the end of the stream, and a close
    /// frees the slot.
    @Test func aHalfCloseReachesTheGuestAndKeepsTheSlotUntilClose() async throws {
        let w = Self.world()
        let started = try await w.startRunning(ssh: true)
        let connection = try await w.coordinator.openSSH(started.runId)
        let half = try #require(connection as? any HalfClosableConnection)
        let first = w.vms.firstChannels?.sshGuests.withLock({ $0.first })
        let guest = try #require(first)
        await half.closeWrite()
        var buffer = [UInt8](repeating: 0, count: 8)
        #expect(Darwin.read(guest, &buffer, 8) == 0)  // the guest reads the end of its input
        _ = "ok".withCString { Darwin.write(guest, $0, 2) }
        #expect(try await connection.read(maxLength: 8) == Array("ok".utf8))
        #expect(await w.coordinator.sshCount(started.runId) == 1)
        Darwin.close(guest)
        #expect(try await connection.read(maxLength: 8) == [])
        connection.close()
        #expect(await w.coordinator.sshCount(started.runId) == 0)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test func anUnknownRunIsNotFound() async throws {
        let w = Self.world()
        #expect(await refused(w, RunID(generator: ULIDGenerator())) == .notFound)
    }

    @Test func aConnectionOpensAndCloseGivesItsSlotBackOnce() async throws {
        let w = Self.world()
        let started = try await w.startRunning(ssh: true)
        let connection = try await w.coordinator.openSSH(started.runId)
        #expect(await w.coordinator.sshCount(started.runId) == 1)
        connection.close()
        connection.close()
        #expect(await w.coordinator.sshCount(started.runId) == 0)
        closeGuests(w)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// Negative: the fifth connection is refused with `capacity`; a slot given back is reusable.
    @Test func theFifthConnectionIsRefused() async throws {
        let w = Self.world()
        let id = try await w.startRunning(ssh: true).runId
        var open: [any GuestConnection] = []
        for _ in 0..<RunCoordinator.maxSSHConnections {
            open.append(try await w.coordinator.openSSH(id))
        }
        do {
            _ = try await w.coordinator.openSSH(id)
            Issue.record("a fifth connection opened")
        } catch {
            #expect(error.code == .capacity)
        }
        #expect(await w.coordinator.sshCount(id) == 4)
        open.removeFirst().close()
        let again = try await w.coordinator.openSSH(id)
        open.append(again)
        closeGuests(w)
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    @Test func theRunsEndClosesEveryConnection() async throws {
        let w = Self.world()
        let id = try await w.startRunning(ssh: true).runId
        let connection = try await w.coordinator.openSSH(id)
        w.agentExits()
        _ = await w.coordinator.end(of: id)
        #expect(try await connection.read(maxLength: 16).isEmpty)
        #expect(await w.coordinator.sshCount(id) == 0)
        closeGuests(w)
    }

    // MARK: Standby

    /// An open connection keeps the run from standby; when it closes the run can go idle; an
    /// open on a run on standby wakes it first.
    @Test func anOpenConnectionBlocksStandbyAndAnOpenWakesTheRun() async throws {
        let time = StandbyTestClock()
        let w = Self.world(clock: time)
        let id = try await w.startRunning(ssh: true).runId
        let connection = try await w.coordinator.openSSH(id)
        time.advance(by: .seconds(120))
        try await Task.sleep(for: .milliseconds(200))
        #expect(!(await w.coordinator.isStandby(id)))

        connection.close()
        #expect(
            await until {
                time.advance(by: .seconds(61))
                return await w.coordinator.isStandby(id)
            })
        let second = try await w.coordinator.openSSH(id)
        let lines = w.log.all
        let resume = try #require(lines.lastIndex(of: "vms.resumeStandby"))
        let open = try #require(lines.lastIndex(of: "channels.openSSH"))
        #expect(resume < open)
        #expect(!(await w.coordinator.isStandby(id)))
        second.close()
        closeGuests(w)
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    /// A connection that cannot half-close.
    private final class PlainConnection: GuestConnection {
        func read(maxLength: Int) async throws(AviaryError) -> [UInt8] { [] }
        func write(_ bytes: [UInt8]) async throws(AviaryError) {}
        func close() {}
    }

    /// Security negative (wrappers): a slot wrapper over a connection that cannot
    /// half-close must not say it can, or the peer never sees the end of the stream. It does
    /// when the inner connection can.
    @Test func theSlotWrapperClaimsHalfCloseOnlyWhenTheInnerCan() throws {
        let plain = SSHSlotConnection.wrap(PlainConnection()) {}
        #expect(!(plain is any HalfClosableConnection))
        let (a, b) = try Self.pair()
        defer { Darwin.close(b) }
        let half = SSHSlotConnection.wrap(
            FileDescriptorConnection(descriptor: a, closer: { Darwin.close(a) })
        ) {}
        #expect(half is any HalfClosableConnection)
        half.close()
    }

    private static func pair() throws -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.EIO) }
        return (fds[0], fds[1])
    }
}
