import Foundation
import Testing

@testable import AviaryAppCore

/// A slow read that runs out of time must not close the connection
/// under a start that still waits for its answer (the daemon then stops the started run).
@Suite struct ConnectionLeasesTests {
    final class FakeConnection: @unchecked Sendable {}

    final class Closed: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [ObjectIdentifier] = []
        func add(_ c: FakeConnection) { lock.withLock { list.append(ObjectIdentifier(c)) } }
        func count(_ c: FakeConnection) -> Int {
            lock.withLock { list.filter { $0 == ObjectIdentifier(c) }.count }
        }
    }

    @Test func aFailedCallLeavesTheConnectionOpenForAnotherUser() {
        let closed = Closed()
        let leases = ConnectionLeases<FakeConnection>(close: { closed.add($0) })
        let (start, firstReused) = leases.acquire { FakeConnection() }
        let (read, reused) = leases.acquire { FakeConnection() }
        #expect(start === read && !firstReused && reused)
        // The read runs out of time: retired and released, but the start still uses it.
        leases.retire(read)
        leases.release(read)
        #expect(closed.count(start) == 0)
        // A new call gets a new connection.
        let (next, nextReused) = leases.acquire { FakeConnection() }
        #expect(next !== start && !nextReused)
        // The start ends: now the retired connection is closed, once.
        leases.release(start)
        #expect(closed.count(start) == 1)
        leases.release(next)
        #expect(closed.count(next) == 0)
    }

    @Test func aRetiredConnectionWithNoUserClosesAtOnce() {
        let closed = Closed()
        let leases = ConnectionLeases<FakeConnection>(close: { closed.add($0) })
        let (c, _) = leases.acquire { FakeConnection() }
        leases.retire(c)
        #expect(closed.count(c) == 0)
        leases.release(c)
        #expect(closed.count(c) == 1)
        #expect(leases.userCount(c) == 0)
        leases.retireKept()
        #expect(closed.count(c) == 1)
    }

    @Test func retireKeptClosesAnIdleConnection() {
        let closed = Closed()
        let leases = ConnectionLeases<FakeConnection>(close: { closed.add($0) })
        let (c, _) = leases.acquire { FakeConnection() }
        leases.release(c)
        #expect(closed.count(c) == 0)
        leases.retireKept()
        #expect(closed.count(c) == 1)
    }

    @Test func firstOfReturnsTheAnswerOrTimesOut() async throws {
        let value = try await firstOf(limit: 5) { 7 }
        #expect(value == 7)
        await #expect(throws: CallTimedOut.self) {
            _ = try await firstOf(limit: 0.05) { () async throws -> Int in
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return 1
            }
        }
    }
}
