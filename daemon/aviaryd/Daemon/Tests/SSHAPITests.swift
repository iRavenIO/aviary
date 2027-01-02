import AviaryKit
import AviaryTestSupport
import Darwin
import Foundation
import Testing

@testable import AviaryRuns
@testable import aviaryd

/// The XPC call `openSSH`: a socket whose bytes the daemon
/// relays to the guest's SSH gate in both directions until either side closes.
@Suite(.ownThreads) struct SSHAPITests {
    /// On a thread of its own: the daemon under test needs the few threads that the tests run on.
    private func readSome(_ descriptor: Int32) async -> [UInt8]? {
        await withCheckedContinuation { done in
            DispatchQueue.global().async { done.resume(returning: Self.blockingRead(descriptor)) }
        }
    }

    private static func blockingRead(_ descriptor: Int32, timeout: Int32 = 30_000) -> [UInt8]? {
        var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&poller, 1, timeout) > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let count = buffer.withUnsafeMutableBytes {
            Darwin.read(descriptor, $0.baseAddress, $0.count)
        }
        return count <= 0 ? [] : Array(buffer.prefix(count))
    }

    @Test func openSSHRelaysBothWaysAndClosesWithTheClient() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        let started = try await client.startRun(validRequest())
        let ssh = try await client.openSSH(started.reply.runId)
        let guest = try #require(fixture.runs.sshGuests.withLock { $0.first })
        // Client to guest.
        try ssh.write(contentsOf: Data("SSH-2.0-client".utf8))
        #expect(await readSome(guest) == Array("SSH-2.0-client".utf8))
        // Guest to client.
        _ = "SSH-2.0-guest".withCString { Darwin.write(guest, $0, 13) }
        #expect(await readSome(ssh.fileDescriptor) == Array("SSH-2.0-guest".utf8))
        // The daemon kept no copy of the client's end: its close reaches the guest.
        try ssh.close()
        var ended = false
        while let chunk = await readSome(guest) {
            if chunk.isEmpty {
                ended = true
                break
            }
        }
        #expect(ended)
        Darwin.close(guest)
        try started.terminal?.close()
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func theGuestClosingEndsTheClientsSocket() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        let started = try await client.startRun(validRequest())
        let ssh = try await client.openSSH(started.reply.runId)
        let guest = try #require(fixture.runs.sshGuests.withLock { $0.first })
        Darwin.close(guest)
        #expect(await readSome(ssh.fileDescriptor) == [])
        try started.terminal?.close()
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    /// Negative: a run with no SSH gate, an unknown run and a malformed id are refused, and no
    /// socket is relayed.
    @Test func openSSHRefusesARunWithoutAGateAndABadId() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        let started = try await client.startRun(validRequest())
        fixture.runs.sshRefused.withLock { $0 = true }
        do {
            _ = try await client.openSSH(started.reply.runId)
            Issue.record("a run with no gate got an SSH connection")
        } catch let error as AviaryError {
            #expect(error.code == .invalidState)
        }
        #expect(fixture.runs.sshGuests.withLock { $0.isEmpty })
        for text in ["not-an-id", String(repeating: "x", count: 5000)] {
            do {
                _ = try await client.openSSH(text)
                Issue.record("a malformed id got an SSH connection")
            } catch let error as AviaryError {
                #expect(error.code == .notFound)
            }
        }
        #expect(fixture.runs.sshAsked.withLock { $0.count } == 1)
        try started.terminal?.close()
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    /// Negative: the caller check applies to openSSH.
    @Test func aPeerThePolicyRefusesGetsNoSSHConnection() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let serving = try await startServe(
            fixture, policy: .sameUser(uid: geteuid() &+ 1), waitForRecovery: false)
        let client = serving.connection()
        await #expect(throws: (any Error).self) {
            _ = try await client.openSSH(FakeRuns.newID().rawValue)
        }
        #expect(fixture.runs.sshAsked.withLock { $0.isEmpty })
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }
}
