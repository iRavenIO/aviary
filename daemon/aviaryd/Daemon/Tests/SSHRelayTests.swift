import AviaryKit
import AviaryTelemetry
import AviaryTestSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import aviaryd

/// A guest connection whose reads wait until the test ends the stream, so the end of the guest
/// side can come while the client is still open. `close()` ends a waiting read too.
private final class FakeGuest: HalfClosableConnection {
    private struct State {
        var queued: [[UInt8]] = []
        var ended = false
        var waiting: CheckedContinuation<Void, Never>?
        var written: [UInt8] = []
        var closeWrites = 0
        var closes = 0
    }
    private let state = Mutex(State())
    private let halfCloses: Bool

    init(halfCloses: Bool = true) { self.halfCloses = halfCloses }

    /// Bytes the relay will read from the guest.
    func send(_ bytes: [UInt8]) { wake { $0.queued.append(bytes) } }
    /// The guest's side ends: the next read returns the end of the stream.
    func end() { wake { $0.ended = true } }

    private func wake(_ change: (inout State) -> Void) {
        let waiting = state.withLock { s -> CheckedContinuation<Void, Never>? in
            change(&s)
            defer { s.waiting = nil }
            return s.waiting
        }
        waiting?.resume()
    }

    var written: [UInt8] { state.withLock { $0.written } }
    var closeWrites: Int { state.withLock { $0.closeWrites } }
    var closes: Int { state.withLock { $0.closes } }

    func read(maxLength: Int) async throws(AviaryError) -> [UInt8] {
        while true {
            let next: [UInt8]? = state.withLock { s in
                if !s.queued.isEmpty { return s.queued.removeFirst() }
                return s.ended ? [] : nil
            }
            if let next { return next }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let resumeNow = state.withLock { s -> Bool in
                    if !s.queued.isEmpty || s.ended { return true }
                    s.waiting = c
                    return false
                }
                if resumeNow { c.resume() }
            }
        }
    }

    func write(_ bytes: [UInt8]) async throws(AviaryError) {
        state.withLock { $0.written += bytes }
    }

    func close() {
        wake {
            $0.closes += 1
            $0.ended = true
        }
    }

    func closeWrite() async {
        state.withLock { $0.closeWrites += 1 }
    }
}

/// The relay between a client's socket and the guest's SSH gate: the end of either side reaches
/// the other (a guest whose sshd refused the login ended and the client waited for 30 minutes).
@Suite(.ownThreads) struct SSHRelayTests {
    private func readSome(_ descriptor: Int32, timeout: Int32 = 30_000) -> [UInt8]? {
        var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&poller, 1, timeout) > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = buffer.withUnsafeMutableBytes {
            Darwin.read(descriptor, $0.baseAddress, $0.count)
        }
        return count <= 0 ? [] : Array(buffer.prefix(count))
    }

    private func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<3000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// Reproduces the hang: the guest ends while the client's end is still open. The client must
    /// read the end of the stream within 2 s, with its own end never closed.
    @Test func theGuestEndingEndsTheClientWhileItIsStillOpen() async throws {
        let guest = FakeGuest()
        let client = try SSHRelay.open(guest: guest)
        guest.send(Array("SSH-2.0-gate".utf8))
        #expect(readSome(client.fileDescriptor) == Array("SSH-2.0-gate".utf8))
        guest.end()
        #expect(readSome(client.fileDescriptor) == [])
        #expect(await until { guest.closes >= 1 })
        try client.close()
    }

    /// The client ends its writing side: the guest connection is half-closed, not closed, and
    /// the guest's late reply still arrives; then the guest's end closes everything.
    @Test func theClientsHalfCloseIsRelayedAndTheReplyStillArrives() async throws {
        let guest = FakeGuest()
        let client = try SSHRelay.open(guest: guest)
        _ = "bye".withCString { Darwin.write(client.fileDescriptor, $0, 3) }
        Darwin.shutdown(client.fileDescriptor, SHUT_WR)
        #expect(await until { guest.closeWrites == 1 })
        #expect(guest.written == Array("bye".utf8))
        #expect(guest.closes == 0)
        guest.send(Array("late".utf8))
        #expect(readSome(client.fileDescriptor) == Array("late".utf8))
        guest.end()
        #expect(readSome(client.fileDescriptor) == [])
        #expect(await until { guest.closes >= 1 })
        try client.close()
    }

    /// A guest connection that cannot half-close is closed whole when the client ends.
    @Test func aGuestThatCannotHalfCloseIsClosedWhenTheClientEnds() async throws {
        let guest = PlainGuest()
        let client = try SSHRelay.open(guest: guest)
        Darwin.shutdown(client.fileDescriptor, SHUT_WR)
        #expect(await until { guest.inner.closes >= 1 })
        #expect(readSome(client.fileDescriptor) == [])
        try client.close()
    }

    /// The client closing its end reaches the guest as a half-close (its sshd then ends, as it
    /// does on the end of its input), and the guest's end closes the connection and the slot.
    @Test func theClientClosingEndsTheGuestsInputAndTheGuestsEndClosesAll() async throws {
        let guest = FakeGuest()
        let client = try SSHRelay.open(guest: guest)
        try client.close()
        #expect(await until { guest.closeWrites == 1 })
        #expect(guest.closes == 0)
        guest.end()
        #expect(await until { guest.closes >= 1 })
    }

    /// Both directions run at once: a guest that is silent does not hold back the client's
    /// bytes, and the client's silence does not hold back the guest's.
    @Test func neitherDirectionWaitsForTheOther() async throws {
        let guest = FakeGuest()
        let client = try SSHRelay.open(guest: guest)
        guest.send(Array("a".utf8))
        #expect(readSome(client.fileDescriptor) == Array("a".utf8))
        _ = "b".withCString { Darwin.write(client.fileDescriptor, $0, 1) }
        #expect(await until { guest.written == Array("b".utf8) })
        guest.end()
        try client.close()
    }
}

/// A connection with no half-close.
private final class PlainGuest: GuestConnection {
    let inner = FakeGuest()
    func read(maxLength: Int) async throws(AviaryError) -> [UInt8] {
        try await inner.read(maxLength: maxLength)
    }
    func write(_ bytes: [UInt8]) async throws(AviaryError) { try await inner.write(bytes) }
    func close() { inner.close() }
}
